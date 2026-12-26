import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:looper_player/core/motion/pause_when_offscreen.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/motion.dart';

/// The picture on top of Looper Connect: a desktop, a music player and a
/// speaker as line symbols in a frame. While Connect is on, light travels
/// between them; off, they dim and stand still.
class ConnectHero extends StatefulWidget {
  const ConnectHero({super.key, required this.enabled});

  final bool enabled;

  @override
  State<ConnectHero> createState() => _ConnectHeroState();
}

class _ConnectHeroState extends State<ConnectHero>
    with TickerProviderStateMixin {
  /// Every loop in the picture fits a whole number of times in a minute.
  late final _time = AnimationController(
    vsync: this,
    duration: const Duration(minutes: 1),
  );
  late final _power =
      AnimationController(vsync: this, duration: AppDurations.long4)
        ..value = widget.enabled ? 1 : 0
        ..addStatusListener((status) {
          if (status == AnimationStatus.dismissed) _time.stop();
        });

  void _sync() {
    final target = widget.enabled ? 1.0 : 0.0;
    if (Motion.reducedOf(context)) {
      _time.stop();
      _power.value = target;
      return;
    }
    if (widget.enabled && !_time.isAnimating) _time.repeat();
    if (_power.value != target) {
      _power.animateTo(target, curve: AppCurves.standard);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(ConnectHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) _sync();
  }

  @override
  void dispose() {
    _time.dispose();
    _power.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AppColors.grey10,
        borderRadius: BorderRadius.circular(AppRadius.xxxl),
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppRadius.xxxl),
        border: Border.all(color: AppColors.grey26),
      ),
      child: PauseWhenOffscreen(
        child: AspectRatio(
          aspectRatio: _HeroPainter.box.aspectRatio,
          child: CustomPaint(painter: _HeroPainter(_time, _power)),
        ),
      ),
    ),
  );
}

class _HeroPainter extends CustomPainter {
  _HeroPainter(this.time, this.power)
    : super(repaint: Listenable.merge([time, power]));

  final Animation<double> time;
  final Animation<double> power;

  /// The drawing's own size; it scales to the frame's width.
  static const box = Size(356, 204);

  static const _line = Color(0xFFD4D4D4);
  static const _faint = Color(0xFF5A5A5A);
  static const _bars = [
    (12.0, 0.0),
    (26.0, 0.55),
    (34.0, 0.2),
    (20.0, 0.8),
    (10.0, 0.35),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / box.width);
    final seconds = time.value * 60;
    final on = power.value;

    /// 0..1..0 over [period] seconds.
    double wave(double period, [double delay = 0]) =>
        (1 - math.cos((seconds + delay) / period * 2 * math.pi)) / 2;

    // Dimmed by colour, as a layer for opacity would cost more.
    Color dim(Color color) =>
        Color.lerp(AppColors.grey10, color, .55 + .45 * on)!;
    Color lit(Color color) => color.withValues(alpha: color.a * on);

    final fill = Paint()..color = AppColors.grey16;
    Paint stroke(Color color, [double width = 2]) => Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final line = stroke(dim(_line));
    final soft = stroke(dim(AppColors.grey88), 1.5);

    void panel(double x, double y, double w, double h, double r) {
      final shape = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, y, w, h),
        Radius.circular(r),
      );
      canvas
        ..drawRRect(shape, fill)
        ..drawRRect(shape, line);
    }

    void ring(Offset center, double radius, [Paint? paint]) => canvas
      ..drawCircle(center, radius, fill)
      ..drawCircle(center, radius, paint ?? line);

    void floating(double dx, double delay, VoidCallback draw) {
      canvas
        ..save()
        ..translate(dx * (1 - on), -3 * wave(5, delay) * on);
      draw();
      canvas.restore();
    }

    final dot = Paint()..color = AppColors.white8;
    for (var y = 11.0; y < box.height; y += 14) {
      for (var x = 10.0; x < box.width; x += 14) {
        canvas.drawCircle(Offset(x, y), .8, dot);
      }
    }

    // The links: dots, and a spark leaving the player on both sides.
    final link = Paint()..color = _faint;
    final spark = stroke(lit(Colors.white), 2.5);
    final travel = Curves.easeInOut.transform(seconds / 2.4 % 1) * 1.4 - .2;
    for (final (from, to) in const [(157.0, 141.0), (239.0, 255.0)]) {
      for (var i = 0; i < 4; i++) {
        canvas.drawCircle(Offset(from + (to - from) * i / 3, 102), 1, link);
      }
      double at(double t) => from + (to - from) * t.clamp(0.0, 1.0);
      final tail = at(travel - .2);
      final head = at(travel + .2);
      if (tail != head && on > 0) {
        canvas.drawLine(Offset(tail, 102), Offset(head, 102), spark);
      }
    }

    floating(-6, 1.4, () {
      canvas
        ..drawLine(const Offset(80, 142), const Offset(80, 166), line)
        ..drawLine(const Offset(58, 167), const Offset(102, 167), line);
      panel(24, 62, 112, 80, 9);
      canvas.drawLine(
        const Offset(25, 126),
        const Offset(135, 126),
        stroke(dim(_faint), 1.5),
      );
      final bar = Paint()..color = lit(_line);
      for (final (i, (height, delay)) in _bars.indexed) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(
              center: Offset(64 + i * 8, 94),
              width: 4,
              height: math.max(4, height * (.25 + .75 * wave(1.2, delay))),
            ),
            const Radius.circular(2),
          ),
          bar,
        );
      }
    });

    floating(6, 3, () {
      const cone = Offset(296, 128);
      panel(260, 62, 72, 105, 12);
      ring(const Offset(296, 84), 8);
      ring(cone, 25);
      ring(
        cone,
        14 * (1 + .16 * wave(1.2) * on),
        stroke(dim(AppColors.grey88)),
      );
      canvas.drawCircle(cone, 3, Paint()..color = dim(_line));
    });

    floating(0, 0, () {
      const wheel = Offset(198, 130);
      panel(162, 37, 72, 130, 14);
      panel(171, 46, 54, 48, 6);
      final note = stroke(lit(_line));
      final head = Paint()..color = lit(_line);
      canvas
        ..drawPath(
          Path()
            ..moveTo(191, 81)
            ..lineTo(191, 61)
            ..lineTo(207, 57)
            ..lineTo(207, 77),
          note,
        )
        ..drawCircle(const Offset(187.5, 81), 4, head)
        ..drawCircle(const Offset(203.5, 77), 4, head);
      ring(wheel, 25);
      ring(wheel, 8);
      canvas.drawPath(
        Path()
          // Menu, previous, next and pause, around the wheel.
          ..moveTo(194, 112)
          ..lineTo(202, 112)
          ..moveTo(183, 127)
          ..lineTo(180, 130)
          ..lineTo(183, 133)
          ..moveTo(213, 127)
          ..lineTo(216, 130)
          ..lineTo(213, 133)
          ..moveTo(195.5, 145)
          ..lineTo(195.5, 149)
          ..moveTo(200.5, 145)
          ..lineTo(200.5, 149),
        soft,
      );
    });
  }

  @override
  bool shouldRepaint(_HeroPainter oldDelegate) =>
      oldDelegate.time != time || oldDelegate.power != power;
}
