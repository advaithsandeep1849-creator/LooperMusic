import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_fonts.dart';

import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/motion.dart';

/// Shared "nothing here yet" layout (icon badge + bold title + dimmed
/// subtitle, optionally followed by an action) - used so every empty grid/
/// list in the app reads at the same tier of polish instead of some falling
/// back to a bare centered [Text]. Mirrors the look [EmptyLibraryView]
/// already established for the Songs/Home empty state.
class EmptyStateCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;

  /// Ignored: empty states are neutral (no accent) in the current design.
  final Color? accentColor;
  final Widget? action;

  const EmptyStateCard({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.accentColor,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final bool reduced = Motion.reducedOf(context);
    // Settles in once when it first appears (a fade and an 8px rise) instead
    // of the empty screen snapping in. Rebuilds don't replay it.
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AppDurations.medium1,
      curve: AppCurves.emphasized,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, reduced ? 0 : 8 * (1 - t)),
          child: child,
        ),
      ),
      child: _card(),
    );
  }

  Widget _card() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s24),
        child: Container(
          decoration: BoxDecoration(
            color: AppColors.grey28,
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          padding: const EdgeInsets.symmetric(
            vertical: AppSpacing.s40,
            horizontal: AppSpacing.s24,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(AppSpacing.s24),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: 0.06),
                ),
                child: Icon(icon, size: 48, color: Colors.white70),
              ),
              const SizedBox(height: AppSpacing.s24),
              Text(
                title.toUpperCase(),
                textAlign: TextAlign.center,
                style: AppFonts.jostStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                  letterSpacing: 2,
                ),
              ),
              if (subtitle != null) ...[
                const SizedBox(height: AppSpacing.s12),
                Text(
                  subtitle!,
                  textAlign: TextAlign.center,
                  style: AppFonts.jostStyle(
                    fontSize: 13,
                    color: Colors.white.withValues(alpha: 0.4),
                    height: 1.5,
                  ),
                ),
              ],
              if (action != null) ...[
                const SizedBox(height: AppSpacing.s36),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
