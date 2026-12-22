import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:looper_player/core/providers/providers.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/motion.dart';
import 'package:looper_player/ui/android/player/expanded/expressive_player_widgets.dart'
    show Cookie12Clipper;

/// Looper Connect's messages: a small pill at the top of the screen with a
/// Material 3 cookie badge, instead of a snackbar over the player bar.
///
/// One at a time: a new message replaces the one on screen. Touches pass
/// through it.
abstract final class ConnectPill {
  static OverlayEntry? _entry;

  static void show(
    String message, {
    IconData icon = Icons.check_rounded,
    bool isError = false,
  }) {
    // An overlay can't be changed while a frame is being built.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback(
        (_) => show(message, icon: icon, isError: isError),
      );
      return;
    }
    final overlay = rootNavigatorKey.currentState?.overlay;
    if (overlay == null) return;
    _remove(_entry);
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => ConnectPillView(
        message: message,
        icon: isError ? Icons.priority_high_rounded : icon,
        isError: isError,
        onDone: () => _remove(entry),
      ),
    );
    _entry = entry;
    overlay.insert(entry);
  }

  static void _remove(OverlayEntry? entry) {
    if (entry == null || !identical(entry, _entry)) return;
    _entry = null;
    entry
      ..remove()
      ..dispose();
  }
}

class ConnectPillView extends StatefulWidget {
  const ConnectPillView({
    super.key,
    required this.message,
    required this.icon,
    required this.isError,
    required this.onDone,
  });

  final String message;
  final IconData icon;
  final bool isError;
  final VoidCallback onDone;

  @override
  State<ConnectPillView> createState() => _ConnectPillViewState();
}

class _ConnectPillViewState extends State<ConnectPillView>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppDurations.medium4,
    reverseDuration: AppDurations.short4,
  );
  Timer? _hold;

  @override
  void initState() {
    super.initState();
    _controller.forward();
    _hold = Timer(Duration(milliseconds: widget.isError ? 4500 : 2600), () {
      _controller.reverse().whenComplete(() {
        if (mounted) widget.onDone();
      });
    });
  }

  @override
  void dispose() {
    _hold?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final badge = widget.isError ? scheme.error : scheme.primary;
    final onBadge = widget.isError ? scheme.onError : scheme.onPrimary;
    final reduced = Motion.reducedOf(context);
    final isDesktop =
        Platform.isLinux || Platform.isWindows || Platform.isMacOS;
    final fade = CurvedAnimation(
      parent: _controller,
      curve: AppCurves.standard,
      reverseCurve: AppCurves.exit,
    );

    final pill = Material(
      type: MaterialType.transparency,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 420),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.s6,
          AppSpacing.s6,
          AppSpacing.s18,
          AppSpacing.s6,
        ),
        decoration: BoxDecoration(
          color: const Color(0xFF0E0E10).withValues(alpha: 0.95),
          borderRadius: BorderRadius.circular(AppRadius.xxxl),
          border: Border.all(color: badge.withValues(alpha: 0.28)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            RotationTransition(
              turns: reduced
                  ? const AlwaysStoppedAnimation(0)
                  : Tween<double>(begin: -0.25, end: 0).animate(fade),
              child: ClipPath(
                clipper: const Cookie12Clipper(),
                child: Container(
                  width: 36,
                  height: 36,
                  color: badge,
                  child: Icon(widget.icon, size: 18, color: onBadge),
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s10),
            Flexible(
              child: Text(
                widget.message,
                maxLines: widget.isError ? 3 : 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return IgnorePointer(
      child: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: Padding(
            // Below the desktop window's own title bar.
            padding: EdgeInsets.fromLTRB(16, isDesktop ? 44 : 8, 16, 0),
            child: Semantics(
              liveRegion: true,
              child: FadeTransition(
                opacity: fade,
                child: reduced
                    ? pill
                    : SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0, -0.8),
                          end: Offset.zero,
                        ).animate(fade),
                        child: pill,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
