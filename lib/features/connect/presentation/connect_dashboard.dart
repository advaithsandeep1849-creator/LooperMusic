import 'package:looper_player/core/theme/app_fonts.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';

const _acid = Color(0xffd9ff74);
const _ink = Color(0xff171d11);

/// A signal field drawn from the connection state. The lines settle when
/// Connect is off and when the system requests reduced motion.
class ConnectDashboard extends StatefulWidget {
  const ConnectDashboard({
    super.key,
    required this.device,
    required this.enabled,
    required this.online,
    required this.paired,
    required this.onChanged,
  });

  final String device;
  final bool enabled;
  final int online;
  final int paired;
  final ValueChanged<bool>? onChanged;

  @override
  State<ConnectDashboard> createState() => _ConnectDashboardState();
}

class _ConnectDashboardState extends State<ConnectDashboard>
    with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 9),
  );

  void _syncMotion() {
    if (widget.enabled && !MediaQuery.disableAnimationsOf(context)) {
      if (!_motion.isAnimating) _motion.repeat();
    } else {
      _motion.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(ConnectDashboard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion();
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.enabled ? _acid : const Color(0xffe0e3d7);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 300);
    return AnimatedContainer(
      duration: duration,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(26),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _SignalField(_motion, widget.enabled),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.graphic_eq_rounded, color: _ink),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'LOOPER CONNECT',
                        style: TextStyle(
                          color: _ink,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.8,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    Semantics(
                      label: 'Enable Looper Connect',
                      child: Switch(
                        value: widget.enabled,
                        onChanged: widget.onChanged,
                        activeTrackColor: _ink,
                        activeThumbColor: _acid,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Text(
                  widget.enabled ? 'On air.' : 'Standby.',
                  style: TextStyle(
                    fontFamily: AppFonts.activeFontFamily,
                    color: _ink,
                    fontSize: 56,
                    height: 1,
                    letterSpacing: -3.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  widget.device,
                  style: const TextStyle(
                    color: _ink,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 42),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    child: Text(
                      '${widget.online} online    /    ${widget.paired} paired',
                      style: const TextStyle(
                        color: _ink,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SignalField extends CustomPainter {
  _SignalField(this.motion, this.enabled) : super(repaint: motion);
  final Animation<double> motion;
  final bool enabled;

  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..color = _ink.withValues(alpha: .5)
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;
    final phase = motion.value * math.pi * 2;
    for (var row = 0; row < 36; row++) {
      final path = Path();
      for (var x = 0; x <= 100; x++) {
        final u = x / 100;
        final envelope = math.exp(-math.pow((u - .67) * 3.7, 2));
        final y =
            size.height * .80 +
            row * 2.7 -
            envelope *
                (enabled ? 63 : 22) *
                (1 + math.sin(u * 8 + row * .052 + phase) * .65);
        final dx = size.width * (.37 + u * .75);
        if (x == 0) {
          path.moveTo(dx, y);
        } else {
          path.lineTo(dx, y);
        }
      }
      canvas.drawPath(path, pen);
    }
  }

  @override
  bool shouldRepaint(_SignalField old) =>
      old.enabled != enabled || old.motion != motion;
}
