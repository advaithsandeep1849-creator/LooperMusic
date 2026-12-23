import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:looper_player/core/providers/providers.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/activity_log.dart';
import 'package:looper_player/core/utils/motion.dart';
import 'package:looper_player/ui/android/player/expanded/expressive_player_widgets.dart'
    show Cookie12Clipper;

import '../connect_profile.dart';
import 'connect_ui.dart';

/// Looper Connect's messages: a small pill at the top of the screen with a
/// Material 3 cookie badge, instead of a snackbar over the player bar.
///
/// One at a time: a new message changes the pill on screen in place, so a run
/// of them (pause, seek, next) is one calm pill, not several flying in.
/// Touches pass through it.
abstract final class ConnectPill {
  static OverlayEntry? _entry;
  static ValueNotifier<ConnectPillContent>? _content;
  static DateTime _shownAt = DateTime(0);

  /// [title] is a first line in bold, [deviceId] the paired device it is
  /// about (shown with its owner's photo). A [isMinor] message doesn't push
  /// away an error or a chat message still being read, and a [isPrivate] one
  /// is not written into the log.
  static void show(
    String message, {
    String? title,
    IconData icon = Icons.check_rounded,
    bool isError = false,
    String? deviceId,
    bool isMinor = false,
    bool isPrivate = false,
  }) {
    // An overlay can't be changed while a frame is being built.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback(
        (_) => show(
          message,
          title: title,
          icon: icon,
          isError: isError,
          deviceId: deviceId,
          isMinor: isMinor,
          isPrivate: isPrivate,
        ),
      );
      return;
    }
    final overlay = rootNavigatorKey.currentState?.overlay;
    if (overlay == null) return;
    final current = _content;
    if (isMinor &&
        current != null &&
        !current.value.isMinor &&
        DateTime.now().difference(_shownAt) < current.value.hold) {
      return;
    }
    ActivityLog.log(
      '[pill] ${isError ? 'error: ' : ''}'
      '${isPrivate ? 'a chat message' : message}',
    );
    _shownAt = DateTime.now();
    final content = ConnectPillContent(
      message: message,
      title: title,
      icon: isError ? Icons.priority_high_rounded : icon,
      isError: isError,
      deviceId: deviceId,
      isMinor: isMinor,
    );
    if (current != null && _entry?.mounted == true) {
      current.value = content;
      return;
    }
    _remove(_entry);
    final notifier = _content = ValueNotifier(content);
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) =>
          ConnectPillView(content: notifier, onDone: () => _remove(entry)),
    );
    _entry = entry;
    overlay.insert(entry);
  }

  static void _remove(OverlayEntry? entry) {
    if (entry == null || !identical(entry, _entry)) return;
    _entry = null;
    _content = null;
    entry
      ..remove()
      ..dispose();
  }
}

class ConnectPillContent {
  const ConnectPillContent({
    required this.message,
    required this.icon,
    this.title,
    this.isError = false,
    this.deviceId,
    this.isMinor = false,
  });

  final String message;
  final String? title;
  final IconData icon;
  final bool isError;
  final String? deviceId;
  final bool isMinor;

  /// Longer texts stay longer: 2.6 s at first, up to 6 s.
  Duration get hold => Duration(
    milliseconds: isError
        ? 4500
        : (2600 + (message.length - 40).clamp(0, 100) * 34),
  );
}

class ConnectPillView extends StatefulWidget {
  const ConnectPillView({
    super.key,
    required this.content,
    required this.onDone,
  });

  final ValueNotifier<ConnectPillContent> content;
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

  late final CurvedAnimation _fade = CurvedAnimation(
    parent: _controller,
    curve: AppCurves.standard,
    reverseCurve: AppCurves.exit,
  );

  @override
  void initState() {
    super.initState();
    widget.content.addListener(_onContent);
    _present();
  }

  void _onContent() {
    setState(() {});
    _present();
  }

  /// Comes in (or stays, or turns around while leaving), then holds.
  void _present() {
    _controller.forward();
    _hold?.cancel();
    _hold = Timer(widget.content.value.hold, () {
      _controller.reverse().whenComplete(() {
        if (mounted) widget.onDone();
      });
    });
  }

  @override
  void dispose() {
    widget.content.removeListener(_onContent);
    _hold?.cancel();
    _fade.dispose();
    _controller.dispose();
    super.dispose();
  }

  /// The cookie with the icon; for a person with a photo, the photo with a
  /// small cookie on its corner.
  Widget _badge(ConnectPillContent content, Color color, Color onColor) {
    Widget cookie(double size, double iconSize) => ClipPath(
      clipper: const Cookie12Clipper(),
      child: Container(
        width: size,
        height: size,
        color: color,
        child: Icon(content.icon, size: iconSize, color: onColor),
      ),
    );
    final id = content.deviceId;
    final profile = id == null ? null : ConnectProfiles.instance.peer(id);
    if (id == null || profile?.photoPath == null && profile?.avatar == null) {
      return cookie(36, 18);
    }
    return SizedBox.square(
      dimension: 36,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          ConnectPeerAvatar(
            deviceId: id,
            fallbackIcon: content.icon,
            size: 36,
          ),
          Positioned(right: -4, bottom: -4, child: cookie(19, 10)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final content = widget.content.value;
    final scheme = Theme.of(context).colorScheme;
    final badge = content.isError ? scheme.error : scheme.primary;
    final onBadge = content.isError ? scheme.onError : scheme.onPrimary;
    final reduced = Motion.reducedOf(context);
    final isDesktop =
        Platform.isLinux || Platform.isWindows || Platform.isMacOS;

    final row = Row(
      key: ObjectKey(content),
      mainAxisSize: MainAxisSize.min,
      children: [
        _badge(content, badge, onBadge),
        const SizedBox(width: AppSpacing.s10),
        Flexible(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (content.title case final title?)
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              Text(
                content.message,
                maxLines: content.isError ? 3 : 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: Colors.white.withValues(
                    alpha: content.title == null ? 1 : 0.8,
                  ),
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    final pill = Material(
      type: MaterialType.transparency,
      child: AnimatedContainer(
        duration: AppDurations.medium2,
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
          // Lifts it off a dark cover, where the pill used to disappear.
          boxShadow: const [
            BoxShadow(
              color: Colors.black38,
              blurRadius: 18,
              offset: Offset(0, 6),
            ),
          ],
        ),
        child: AnimatedSize(
          duration: reduced ? Duration.zero : AppDurations.medium2,
          curve: AppCurves.standard,
          clipBehavior: Clip.none,
          child: AnimatedSwitcher(
            duration: AppDurations.short4,
            // Only the new text sets the size; the old one fades on top.
            layoutBuilder: (current, previous) => Stack(
              alignment: Alignment.centerLeft,
              children: [
                for (final old in previous)
                  Positioned.fill(
                    child: ClipRect(
                      child: OverflowBox(
                        alignment: Alignment.centerLeft,
                        maxHeight: double.infinity,
                        child: old,
                      ),
                    ),
                  ),
                ?current,
              ],
            ),
            child: row,
          ),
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
                opacity: _fade,
                child: reduced
                    ? pill
                    : SlideTransition(
                        position: Tween<Offset>(
                          begin: const Offset(0, -0.8),
                          end: Offset.zero,
                        ).animate(_fade),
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
