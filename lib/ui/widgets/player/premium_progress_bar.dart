import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'squiggly_slider/slider.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/features/settings/presentation/providers/settings_notifier.dart';
import 'package:looper_player/core/utils/ui_utils.dart';
import 'package:looper_player/features/settings/domain/progress_bar_style.dart';

import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/ui/widgets/player/seek/song_pulse.dart';
import 'package:looper_player/ui/widgets/player/styled_seek_track.dart';
import 'package:looper_player/ui/widgets/player/seek_buffering.dart';

class ExpressiveSlider extends ConsumerStatefulWidget {
  final Duration position;
  final Duration duration;
  final bool isPlaying;
  final ValueChanged<Duration> onSeek;
  final VoidCallback? onSeekStart;
  final VoidCallback? onSeekEnd;
  final Color color;
  final bool showTimestamps;
  final Duration? buffer;
  final bool isStreaming;

  /// Overrides the style from settings - used by the settings preview to
  /// show unsaved changes live.
  final ProgressBarStyle? style;

  const ExpressiveSlider({
    super.key,
    required this.position,
    required this.duration,
    required this.isPlaying,
    required this.onSeek,
    this.onSeekStart,
    this.onSeekEnd,
    required this.color,
    this.showTimestamps = true,
    this.buffer,
    this.isStreaming = false,
    this.style,
  });

  @override
  ConsumerState<ExpressiveSlider> createState() => _ExpressiveSliderState();
}

class _ExpressiveSliderState extends ConsumerState<ExpressiveSlider> {
  double? _dragValue;

  String _formatDuration(Duration duration) {
    return UiUtils.formatPlaybackDuration(
      duration,
      showHours: widget.duration.inHours > 0,
    );
  }

  Widget _buildAnimatedDuration(String durationStr, bool isRightAligned) {
    final settings = ref.watch(settingsProvider);
    if (settings.disableAnimatedDuration) {
      return Text(
        durationStr,
        style: AppFonts.jostStyle(
          color: Colors.white,
          fontWeight: FontWeight.w600,
          fontSize: 14,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: isRightAligned
          ? MainAxisAlignment.end
          : MainAxisAlignment.start,
      children: durationStr.characters.map((char) {
        return SizedBox(
          width: char == ':' ? 5 : 9,
          child: AnimatedSwitcher(
            duration: AppDurations.medium2,
            transitionBuilder: (Widget child, Animation<double> animation) {
              final isIn = (child as Text).data == char;
              // Digits roll through a clip: no fade, because a fading digit
              // is a GPU save-layer, and the clock changed every second -
              // most of the player screen's per-frame layers came from here.
              return ClipRect(
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: Offset(0.0, isIn ? 1.0 : -1.0),
                    end: Offset.zero,
                  ).animate(animation),
                  child: child,
                ),
              );
            },
            child: Text(
              char,
              key: ValueKey(char),
              style: AppFonts.jostStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
                fontSize: 12,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
              textAlign: TextAlign.center,
            ),
          ),
        );
      }).toList(),
    );
  }

  void _onChanged(double val) {
    setState(() => _dragValue = val);
    widget.onSeek(widget.duration * val);
  }

  void _onChangeStart(double val) {
    setState(() => _dragValue = val);
    widget.onSeekStart?.call();
  }

  void _onChangeEnd(double val) {
    setState(() => _dragValue = null);
    widget.onSeekEnd?.call();
  }

  /// Flat for the first 12% of the song (the "wave from start" setting being
  /// off), then grows in over the next 6% instead of popping in at 12%.
  static double _startRamp(double progress) =>
      AppCurves.inOut.transform(((progress - 0.12) / 0.06).clamp(0.0, 1.0));

  Widget _buildStyledSlider(
    double displayValue,
    double? secondaryTrackValue,
    ProgressBarStyle style,
  ) {
    if (style.hasCustomDesign) {
      return SizedBox(
        height: ProgressBarStyle.defaultThumbHeight,
        child: StyledSeekTrack(
          design: style.design,
          fraction: displayValue,
          bufferFraction: secondaryTrackValue,
          demo: widget.style != null,
          isPlaying: widget.isPlaying,
          activeColor: widget.color,
          inactiveOpacity: style.inactiveOpacity,
          height: ProgressBarStyle.defaultThumbHeight,
          style: style,
          onTapSeek: (f) {
            widget.onSeek(widget.duration * f);
          },
          onScrubStart: _onChangeStart,
          onScrubUpdate: _onChanged,
          onScrubEnd: () => _onChangeEnd(displayValue),
        ),
      );
    }

    final bool showWave =
        style.wave &&
        style.effectsOn &&
        (widget.isPlaying || style.freezeWhenPaused);
    final double targetAmplitude = showWave
        ? style.waveHeight *
              (style.waveFromStart ? 1.0 : _startRamp(displayValue))
        : 0.0;
    final Color inactive = Colors.white.withValues(
      alpha: style.inactiveOpacity,
    );
    final Color secondaryColor = Colors.white.withValues(
      alpha: (style.inactiveOpacity * 2).clamp(0.0, 1.0),
    );
    final double thumbWidth = switch (style.thumbStyle) {
      ProgressThumbStyle.pill || ProgressThumbStyle.native => style.thumbWidth,
      ProgressThumbStyle.round => style.thumbHeight,
      ProgressThumbStyle.none => 0,
    };
    final double thumbHeight = style.thumbStyle == ProgressThumbStyle.none
        ? 0
        : style.thumbHeight;

    if (style.colourWave || style.glowWave || style.prismWave) {
      return SizedBox(
        height: ProgressBarStyle.defaultThumbHeight,
        child: _ColourWaveSeekBar(
          value: displayValue,
          secondaryTrackValue: secondaryTrackValue,
          activeColor: widget.color,
          inactiveColor: inactive,
          secondaryColor: secondaryColor,
          style: style,
          isPlaying: widget.isPlaying,
          kind: style.kind,
          onChanged: _onChanged,
          onChangeStart: _onChangeStart,
          onChangeEnd: _onChangeEnd,
        ),
      );
    }

    // Fixed at the default bar's height (its 16dp thumb) whatever the style,
    // so thicker bars, taller thumbs or no thumb never move the player's
    // layout - bigger parts just paint past it (nothing up the tree clips).
    return SizedBox(
      height: ProgressBarStyle.defaultThumbHeight,
      child: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          trackHeight: style.thickness,
          activeTrackColor: widget.color,
          inactiveTrackColor: inactive,
          secondaryActiveTrackColor: secondaryColor,
          thumbShape: LineThumbShape(
            thumbHeight: thumbHeight,
            thumbWidth: thumbWidth,
            growOnDrag: style.growThumbOnDrag,
          ),
          overlayShape: SliderComponentShape.noOverlay,
        ),
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0.0, end: targetAmplitude),
          duration: AppDurations.medium3,
          curve: AppCurves.inOutCubic,
          builder: (context, amplitude, child) => BeatBuilder(
            enabled: style.wave && style.effectsOn && style.beatFx,
            demo: widget.style != null,
            demoPlaying: widget.isPlaying,
            // The wave leaps with each beat.
            builder: (context, beat) => SeekBuffering(
              builder: (effect) => SquigglySlider(
                buffering: effect,
                value: displayValue,
                secondaryTrackValue: secondaryTrackValue,
                onChanged: _onChanged,
                onChangeStart: _onChangeStart,
                onChangeEnd: _onChangeEnd,
                activeColor: widget.color,
                inactiveColor: inactive,
                secondaryActiveColor: secondaryColor,
                squiggleAmplitude: amplitude * (1 + 0.6 * beat),
                squiggleWavelength: style.squiggleWavelength,
                squiggleSpeed: style.waveSpeed,
                squiggleAnimating:
                    widget.isPlaying && style.effectsOn && style.ambientFx,
                thumbGap: style.thumbGap,
                useLineThumb: false,
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final double progress = widget.duration.inMilliseconds > 0
        ? (widget.position.inMilliseconds / widget.duration.inMilliseconds)
              .clamp(0.0, 1.0)
        : 0.0;

    final displayValue = _dragValue ?? progress;
    final displayPosition = _dragValue != null
        ? widget.duration * _dragValue!
        : widget.position;

    final double? secondaryTrackValue =
        widget.isStreaming &&
            widget.duration > Duration.zero &&
            widget.buffer != null
        ? (widget.buffer!.inMilliseconds / widget.duration.inMilliseconds)
              .clamp(0.0, 1.0)
        : null;

    final sliderWidget = _buildStyledSlider(
      displayValue,
      secondaryTrackValue,
      widget.style ??
          ref.watch(settingsProvider.select(ProgressBarStyle.fromSettings)),
    );

    final showRemaining = ref.watch(
      settingsProvider.select((s) => s.showRemainingTime ?? false),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        sliderWidget,
        if (widget.showTimestamps) ...[
          const SizedBox(height: AppSpacing.s8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s3),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                _buildAnimatedDuration(_formatDuration(displayPosition), false),
                _buildAnimatedDuration(
                  UiUtils.formatTotalOrRemaining(
                    displayPosition,
                    widget.duration,
                    showRemaining: showRemaining,
                    showHours: widget.duration.inHours > 0,
                  ),
                  true,
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class LineThumbShape extends SliderComponentShape {
  final double thumbHeight;
  final double thumbWidth;

  /// Grow the thumb a little while it's being dragged.
  final bool growOnDrag;

  const LineThumbShape({
    this.thumbHeight = 12,
    this.thumbWidth = 2,
    this.growOnDrag = false,
  });

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) {
    return Size(thumbWidth, thumbHeight);
  }

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    if (thumbWidth <= 0 || thumbHeight <= 0) return;
    final double grow = growOnDrag ? 1 + 0.35 * activationAnimation.value : 1;
    final Canvas canvas = context.canvas;
    final Paint paint = Paint()
      ..color = sliderTheme.thumbColor ?? Colors.white
      ..style = PaintingStyle.fill;

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: center,
          width: thumbWidth * grow,
          height: thumbHeight * grow,
        ),
        Radius.circular(thumbWidth * grow / 2),
      ),
      paint,
    );
  }
}

/// Samsung Now Bar-inspired animated waveform seek bar using Looper's already
/// extracted [activeColor] without any extra palette extraction.
class _ColourWaveSeekBar extends StatefulWidget {
  const _ColourWaveSeekBar({
    required this.value,
    required this.secondaryTrackValue,
    required this.activeColor,
    required this.inactiveColor,
    required this.secondaryColor,
    required this.style,
    required this.isPlaying,
    required this.kind,
    required this.onChanged,
    required this.onChangeStart,
    required this.onChangeEnd,
  });

  final double value;
  final double? secondaryTrackValue;
  final Color activeColor;
  final Color inactiveColor;
  final Color secondaryColor;
  final ProgressBarStyle style;
  final bool isPlaying;
  final ProgressBarKind kind;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeStart;
  final ValueChanged<double> onChangeEnd;

  @override
  State<_ColourWaveSeekBar> createState() => _ColourWaveSeekBarState();
}

class _ColourWaveSeekBarState extends State<_ColourWaveSeekBar>
    with TickerProviderStateMixin {
  late final AnimationController _phaseController;
  late final AnimationController _activityController;
  bool _isDragging = false;

  @override
  void initState() {
    super.initState();
    _phaseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1900),
    );
    _activityController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
      value: (widget.isPlaying || widget.style.freezeWhenPaused) ? 1.0 : 0.25,
    );
    if (widget.isPlaying) {
      _phaseController.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant _ColourWaveSeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isPlaying != oldWidget.isPlaying) {
      if (widget.isPlaying) {
        _phaseController.repeat();
        _activityController.animateTo(1.0, curve: Curves.easeOutCubic);
      } else {
        _phaseController.stop();
        final rest = widget.style.freezeWhenPaused ? 1.0 : 0.25;
        _activityController.animateTo(rest, curve: Curves.easeOutCubic);
      }
    } else if (!widget.isPlaying &&
        widget.style.freezeWhenPaused != oldWidget.style.freezeWhenPaused) {
      _activityController.animateTo(
        widget.style.freezeWhenPaused ? 1.0 : 0.25,
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  void dispose() {
    _phaseController.dispose();
    _activityController.dispose();
    super.dispose();
  }

  double _fractionForDx(double dx, double width) {
    if (width <= 0) return 0.0;
    return (dx / width).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (d) {
            setState(() => _isDragging = true);
            widget.onChangeStart(_fractionForDx(d.localPosition.dx, width));
          },
          onHorizontalDragUpdate: (d) {
            widget.onChanged(_fractionForDx(d.localPosition.dx, width));
          },
          onHorizontalDragEnd: (d) {
            setState(() => _isDragging = false);
            widget.onChangeEnd(widget.value.clamp(0.0, 1.0));
          },
          onTapDown: (d) {
            final v = _fractionForDx(d.localPosition.dx, width);
            widget.onChangeStart(v);
            widget.onChanged(v);
            widget.onChangeEnd(v);
          },
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: Listenable.merge([
                _phaseController,
                _activityController,
              ]),
              builder: (context, _) {
                return CustomPaint(
                  size: Size(width, ProgressBarStyle.defaultThumbHeight),
                  painter: switch (widget.kind) {
                    ProgressBarKind.glowWave => _GlowWavePainter(
                        value: widget.value.clamp(0.0, 1.0),
                        secondaryValue:
                            widget.secondaryTrackValue?.clamp(0.0, 1.0),
                        phase: _phaseController.value,
                        activity: _activityController.value,
                        activeColor: widget.activeColor,
                        inactiveColor: widget.inactiveColor,
                        secondaryColor: widget.secondaryColor,
                        style: widget.style,
                        isDragging: _isDragging,
                      ),
                    ProgressBarKind.prismWave => _PrismWavePainter(
                        value: widget.value.clamp(0.0, 1.0),
                        secondaryValue:
                            widget.secondaryTrackValue?.clamp(0.0, 1.0),
                        phase: _phaseController.value,
                        activity: _activityController.value,
                        activeColor: widget.activeColor,
                        inactiveColor: widget.inactiveColor,
                        secondaryColor: widget.secondaryColor,
                        style: widget.style,
                        isDragging: _isDragging,
                      ),
                    _ => _ColourWavePainter(
                        value: widget.value.clamp(0.0, 1.0),
                        secondaryValue:
                            widget.secondaryTrackValue?.clamp(0.0, 1.0),
                        phase: _phaseController.value,
                        activity: _activityController.value,
                        activeColor: widget.activeColor,
                        inactiveColor: widget.inactiveColor,
                        secondaryColor: widget.secondaryColor,
                        style: widget.style,
                        isDragging: _isDragging,
                      ),
                  },
                );
              },
            ),
          ),
        );
      },
    );
  }
}

class _ColourWavePainter extends CustomPainter {
  _ColourWavePainter({
    required this.value,
    required this.secondaryValue,
    required this.phase,
    required this.activity,
    required this.activeColor,
    required this.inactiveColor,
    required this.secondaryColor,
    required this.style,
    required this.isDragging,
  });

  final double value;
  final double? secondaryValue;
  final double phase;
  final double activity;
  final Color activeColor;
  final Color inactiveColor;
  final Color secondaryColor;
  final ProgressBarStyle style;
  final bool isDragging;
  final Paint _paint = Paint()..style = PaintingStyle.fill;

  @override
  void paint(Canvas canvas, Size size) {
    final centerY = size.height / 2;
    final thumbX = (size.width * value).clamp(0.0, size.width);

    final double thumbWidth = switch (style.thumbStyle) {
      ProgressThumbStyle.pill || ProgressThumbStyle.native => style.thumbWidth,
      ProgressThumbStyle.round => style.thumbHeight,
      ProgressThumbStyle.none => 0,
    };
    final double thumbHeight = style.thumbStyle == ProgressThumbStyle.none
        ? 0
        : style.thumbHeight;
    final double grow = (isDragging && style.growThumbOnDrag) ? 1.35 : 1.0;
    final double effectiveThumbW = thumbWidth * grow;
    final double effectiveThumbH = thumbHeight * grow;
    final double gap = effectiveThumbW > 0 ? (effectiveThumbW / 2 + style.thumbGap) : 0;

    // Bar geometry: smooth rounded vertical pills.
    final barWidth = (style.thickness * 0.62).clamp(2.4, 5.0);
    final step = barWidth + 3.0;
    final barCount = math.max(1, (size.width / step).floor());
    final maxAmp = (style.thickness * 0.7 + style.waveHeight * 1.45).clamp(
      6.0,
      size.height * 0.92,
    );
    final minBarH = (style.thickness * 0.72).clamp(2.5, 6.0);

    final highlightColor =
        Color.lerp(activeColor, Colors.white, 0.35) ?? activeColor;
    final paint = _paint;

    final phaseRad = phase * 2 * math.pi;

    for (var i = 0; i < barCount; i++) {
      final x = i * step + barWidth / 2;
      if (gap > 0 && (x - thumbX).abs() < gap) {
        continue;
      }

      // Multi-harmonic organic wave envelope (integer phase multipliers for seamless loop).
      final n1 = math.sin(phaseRad + i * 0.42);
      final n2 = math.cos(phaseRad * 2 - i * 0.27);
      final envelope = ((0.55 + 0.30 * n1 + 0.15 * n2)).clamp(0.15, 1.0);
      final barH = minBarH + (maxAmp - minBarH) * envelope * activity;

      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(x, centerY),
          width: barWidth,
          height: barH,
        ),
        Radius.circular(barWidth / 2),
      );

      if (x <= thumbX) {
        // Subtle color sweep toward the active thumb using extracted UI color.
        final progressT = thumbX > 0 ? (x / thumbX).clamp(0.0, 1.0) : 0.0;
        paint.color =
            Color.lerp(activeColor, highlightColor, progressT * 0.65) ??
            activeColor;
      } else if (secondaryValue != null && x <= size.width * secondaryValue!) {
        paint.color = secondaryColor;
      } else {
        paint.color = inactiveColor;
      }

      canvas.drawRRect(rect, paint);
    }

    if (effectiveThumbW > 0 && effectiveThumbH > 0) {
      paint.color = Colors.white;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(thumbX, centerY),
            width: effectiveThumbW,
            height: effectiveThumbH,
          ),
          Radius.circular(effectiveThumbW / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ColourWavePainter old) {
    return old.value != value ||
        old.secondaryValue != secondaryValue ||
        old.phase != phase ||
        old.activity != activity ||
        old.activeColor != activeColor ||
        old.inactiveColor != inactiveColor ||
        old.style != style ||
        old.isDragging != isDragging;
  }
}

/// One UI 9-inspired glowing, filled symmetric fluid wave ribbon on the active
/// track with a clean flat inactive track, using Looper's extracted [activeColor].
class _GlowWavePainter extends CustomPainter {
  _GlowWavePainter({
    required this.value,
    required this.secondaryValue,
    required this.phase,
    required this.activity,
    required this.activeColor,
    required this.inactiveColor,
    required this.secondaryColor,
    required this.style,
    required this.isDragging,
  });

  final double value;
  final double? secondaryValue;
  final double phase;
  final double activity;
  final Color activeColor;
  final Color inactiveColor;
  final Color secondaryColor;
  final ProgressBarStyle style;
  final bool isDragging;

  final Paint _trackPaint = Paint()..style = PaintingStyle.stroke..strokeCap = StrokeCap.round;
  final Paint _glowPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  final Paint _fillPaint = Paint()..style = PaintingStyle.fill;
  final Paint _thumbPaint = Paint()..style = PaintingStyle.fill;

  @override
  void paint(Canvas canvas, Size size) {
    final centerY = size.height / 2;
    final thumbX = (size.width * value).clamp(0.0, size.width);

    final double thumbWidth = switch (style.thumbStyle) {
      ProgressThumbStyle.pill || ProgressThumbStyle.native => style.thumbWidth,
      ProgressThumbStyle.round => style.thumbHeight,
      ProgressThumbStyle.none => 0,
    };
    final double thumbHeight = style.thumbStyle == ProgressThumbStyle.none
        ? 0
        : style.thumbHeight;
    final double grow = (isDragging && style.growThumbOnDrag) ? 1.35 : 1.0;
    final double effectiveThumbW = thumbWidth * grow;
    final double effectiveThumbH = thumbHeight * grow;
    final double gap = effectiveThumbW > 0 ? (effectiveThumbW / 2 + style.thumbGap) : 0;

    // 1. Flat inactive track right of the thumb.
    final inactiveStart = (thumbX + gap).clamp(0.0, size.width);
    if (inactiveStart < size.width) {
      _trackPaint
        ..strokeWidth = style.thickness.clamp(2.5, 6.0)
        ..color = inactiveColor;
      canvas.drawLine(
        Offset(inactiveStart, centerY),
        Offset(size.width, centerY),
        _trackPaint,
      );
      if (secondaryValue != null) {
        final secEnd = (size.width * secondaryValue!).clamp(inactiveStart, size.width);
        if (secEnd > inactiveStart) {
          _trackPaint.color = secondaryColor;
          canvas.drawLine(
            Offset(inactiveStart, centerY),
            Offset(secEnd, centerY),
            _trackPaint,
          );
        }
      }
    }

    // 2. Glowing filled symmetric fluid wave ribbon left of the thumb.
    final activeEnd = (thumbX - gap).clamp(0.0, size.width);
    if (activeEnd > 2.0) {
      final baseHalf = (style.thickness * 0.48).clamp(1.3, 3.2);
      final maxHalf = (baseHalf + style.waveHeight * 1.45).clamp(
        4.0,
        size.height * 0.46,
      );
      final phaseRad = phase * 2 * math.pi;
      const steps = 44;

      final path = Path();
      // Top edge (left -> right)
      for (var i = 0; i <= steps; i++) {
        final t = i / steps;
        final x = activeEnd * t;
        final taper = math.sin(math.pi * t);
        final swell =
            0.58 +
            0.27 * math.sin(phaseRad + t * 7.2) +
            0.15 * math.cos(-phaseRad * 2 - t * 11.4);
        final halfH =
            baseHalf + (maxHalf - baseHalf) * taper * swell.clamp(0.15, 1.0) * activity;
        final y = centerY - halfH;
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      // Bottom edge (right -> left)
      for (var i = steps; i >= 0; i--) {
        final t = i / steps;
        final x = activeEnd * t;
        final taper = math.sin(math.pi * t);
        final swell =
            0.58 +
            0.27 * math.sin(phaseRad + t * 7.2) +
            0.15 * math.cos(-phaseRad * 2 - t * 11.4);
        final halfH =
            baseHalf + (maxHalf - baseHalf) * taper * swell.clamp(0.15, 1.0) * activity;
        path.lineTo(x, centerY + halfH);
      }
      path.close();

      final hsl = HSLColor.fromColor(activeColor);
      final midColor = hsl
          .withHue((hsl.hue + 22) % 360)
          .withSaturation((hsl.saturation * 1.08).clamp(0.0, 1.0))
          .toColor();
      final tipColor = Color.lerp(activeColor, Colors.white, 0.55) ?? activeColor;

      final bounds = Rect.fromLTWH(0, centerY - maxHalf, activeEnd, maxHalf * 2);
      final shader = LinearGradient(
        colors: [
          activeColor.withValues(alpha: 0.78),
          midColor,
          tipColor,
        ],
      ).createShader(bounds);

      _glowPaint
        ..color = activeColor.withValues(alpha: 0.16)
        ..strokeWidth = 7.0;
      canvas.drawPath(path, _glowPaint);
      _glowPaint
        ..color = activeColor.withValues(alpha: 0.28)
        ..strokeWidth = 3.5;
      canvas.drawPath(path, _glowPaint);

      _fillPaint.shader = shader;
      canvas.drawPath(path, _fillPaint);
    }

    // 3. Thumb (kept per user request).
    if (effectiveThumbW > 0 && effectiveThumbH > 0) {
      _thumbPaint.color = Colors.white;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(thumbX, centerY),
            width: effectiveThumbW,
            height: effectiveThumbH,
          ),
          Radius.circular(effectiveThumbW / 2),
        ),
        _thumbPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _GlowWavePainter old) {
    return old.value != value ||
        old.secondaryValue != secondaryValue ||
        old.phase != phase ||
        old.activity != activity ||
        old.activeColor != activeColor ||
        old.inactiveColor != inactiveColor ||
        old.style != style ||
        old.isDragging != isDragging;
  }
}

/// 5th progress bar style: mixes Colour Wave's vertical spectrum rhythm with
/// Widget Island's layered translucent multi-color wave hills above the track,
/// using Looper's already-extracted [activeColor] (no double extraction).
class _PrismWavePainter extends CustomPainter {
  _PrismWavePainter({
    required this.value,
    required this.secondaryValue,
    required this.phase,
    required this.activity,
    required this.activeColor,
    required this.inactiveColor,
    required this.secondaryColor,
    required this.style,
    required this.isDragging,
  });

  final double value;
  final double? secondaryValue;
  final double phase;
  final double activity;
  final Color activeColor;
  final Color inactiveColor;
  final Color secondaryColor;
  final ProgressBarStyle style;
  final bool isDragging;

  final Paint _trackPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;
  final Paint _hillPaint = Paint()..style = PaintingStyle.fill;
  final Paint _barPaint = Paint()..style = PaintingStyle.fill;

  @override
  void paint(Canvas canvas, Size size) {
    final centerY = size.height * 0.78;
    final thumbX = (size.width * value).clamp(0.0, size.width);

    final double thumbWidth = switch (style.thumbStyle) {
      ProgressThumbStyle.pill || ProgressThumbStyle.native => style.thumbWidth,
      ProgressThumbStyle.round => style.thumbHeight,
      ProgressThumbStyle.none => 0,
    };
    final double thumbHeight = style.thumbStyle == ProgressThumbStyle.none
        ? 0
        : style.thumbHeight;
    final double grow = (isDragging && style.growThumbOnDrag) ? 1.35 : 1.0;
    final double effectiveThumbW = thumbWidth * grow;
    final double effectiveThumbH = thumbHeight * grow;
    final double gap = effectiveThumbW > 0 ? (effectiveThumbW / 2 + style.thumbGap) : 0;

    final activeEnd = (thumbX - gap).clamp(0.0, size.width);
    final inactiveStart = (thumbX + gap).clamp(0.0, size.width);
    final phaseRad = phase * 2 * math.pi;

    // 1. Layered translucent multi-color wave hills above the active track.
    // Use pixel-space wavelength so the first 1/4th of the bar never squishes
    // multiple lobes into a narrow span, and ramp amplitude smoothly at the start.
    if (activeEnd > 6.0) {
      final hsl = HSLColor.fromColor(activeColor);
      // Harmonious analogous/tonal palette anchored on the extracted main shade
      // (e.g. red -> deep crimson/scarlet -> warm dark orange).
      final deepShade = hsl
          .withHue((hsl.hue - 12 + 360) % 360)
          .withSaturation((hsl.saturation * 1.1).clamp(0.3, 1.0))
          .withLightness((hsl.lightness * 0.72).clamp(0.18, 0.55))
          .toColor();
      final warmAnalogous = hsl
          .withHue((hsl.hue + 18) % 360)
          .withSaturation((hsl.saturation * 1.08).clamp(0.3, 1.0))
          .withLightness((hsl.lightness * 0.96).clamp(0.28, 0.72))
          .toColor();
      final layerColors = [
        deepShade.withValues(alpha: 0.62),
        warmAnalogous.withValues(alpha: 0.64),
        activeColor.withValues(alpha: 0.80),
      ];
      final startRamp =
          (activeEnd / (size.width * 0.14).clamp(24.0, 80.0)).clamp(0.25, 1.0);
      final maxHillH =
          ((size.height * 0.88 + style.waveHeight * 1.45).clamp(12.0, 22.0)) *
          startRamp;
      final steps = math.max(16, (activeEnd / 4.0).round().clamp(16, 56));

      for (var layer = 0; layer < 3; layer++) {
        final path = Path()..moveTo(0, centerY);
        final pxFreq = 0.036 + layer * 0.013;
        final offset = layer * 1.45;
        // Exact integer phase multipliers guarantee zero jump at loop wrap (0 <-> 2π).
        final phaseMult1 = layer == 1 ? 2 : 1;
        final phaseMult2 = layer == 2 ? -2 : -1;
        for (var i = 0; i <= steps; i++) {
          final t = i / steps;
          final x = activeEnd * t;
          // Smooth end taper so hills rise & fall cleanly into the baseline.
          final taper = math.pow(math.sin(math.pi * t), 0.75).toDouble();
          final wave =
              0.56 +
              0.29 * math.sin(phaseRad * phaseMult1 + x * pxFreq + offset) +
              0.15 * math.cos(phaseRad * phaseMult2 - x * (pxFreq * 1.35));
          final h = maxHillH * taper * wave.clamp(0.15, 1.0) * activity;
          path.lineTo(x, centerY - h);
        }
        path
          ..lineTo(activeEnd, centerY)
          ..close();

        _hillPaint.color = layerColors[layer];
        canvas.drawPath(path, _hillPaint);
      }
    }

    // 2. Clean active baseline under the wave hills + flat inactive line.
    if (activeEnd > 0) {
      _trackPaint
        ..strokeWidth = style.thickness.clamp(2.5, 5.5)
        ..color = activeColor;
      canvas.drawLine(
        Offset(0, centerY),
        Offset(activeEnd, centerY),
        _trackPaint,
      );
    }

    if (inactiveStart < size.width) {
      _trackPaint
        ..strokeWidth = style.thickness.clamp(2.5, 5.5)
        ..color = inactiveColor;
      canvas.drawLine(
        Offset(inactiveStart, centerY),
        Offset(size.width, centerY),
        _trackPaint,
      );
      if (secondaryValue != null) {
        final secEnd = (size.width * secondaryValue!).clamp(inactiveStart, size.width);
        if (secEnd > inactiveStart) {
          _trackPaint.color = secondaryColor;
          canvas.drawLine(
            Offset(inactiveStart, centerY),
            Offset(secEnd, centerY),
            _trackPaint,
          );
        }
      }
    }

    // 3. Thumb.
    if (effectiveThumbW > 0 && effectiveThumbH > 0) {
      _barPaint.color = Colors.white;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(thumbX, centerY),
            width: effectiveThumbW,
            height: effectiveThumbH,
          ),
          Radius.circular(effectiveThumbW / 2),
        ),
        _barPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PrismWavePainter old) {
    return old.value != value ||
        old.secondaryValue != secondaryValue ||
        old.phase != phase ||
        old.activity != activity ||
        old.activeColor != activeColor ||
        old.inactiveColor != inactiveColor ||
        old.style != style ||
        old.isDragging != isDragging;
  }
}
