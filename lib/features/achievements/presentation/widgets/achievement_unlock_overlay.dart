import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/theme/app_tokens.dart';

import '../achievements_notifier.dart';
import 'achievement_badge.dart';

class AchievementUnlockOverlay extends ConsumerStatefulWidget {
  const AchievementUnlockOverlay({super.key});

  @override
  ConsumerState<AchievementUnlockOverlay> createState() =>
      _AchievementUnlockOverlayState();
}

class _AchievementUnlockOverlayState
    extends ConsumerState<AchievementUnlockOverlay> {
  Timer? _dismissTimer;

  @override
  void dispose() {
    _dismissTimer?.cancel();
    super.dispose();
  }

  void _scheduleDismiss() {
    _dismissTimer?.cancel();
    _dismissTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        ref.read(achievementsProvider.notifier).dismissToast();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final batch = ref.watch(achievementsProvider.select((s) => s.toastBatch));
    if (batch.isNotEmpty) {
      _scheduleDismiss();
    }

    final first = batch.isNotEmpty ? batch.first : null;
    final title = batch.length > 1
        ? '${batch.length} Secrets Discovered!'
        : (first?.title ?? '');
    final subtitle = batch.length > 1
        ? '${first!.title} + ${batch.length - 1} more • Check your Account menu'
        : 'Secret Unlocked • Check your Account menu';

    return IgnorePointer(
      ignoring: batch.isEmpty,
      child: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: AnimatedSlide(
            duration: AppDurations.medium2,
            curve: AppCurves.standard,
            offset: batch.isEmpty ? const Offset(0, -1.5) : Offset.zero,
            child: AnimatedOpacity(
              duration: AppDurations.medium1,
              opacity: batch.isEmpty ? 0 : 1,
              child: first == null
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.s16,
                        AppSpacing.s10,
                        AppSpacing.s16,
                        0,
                      ),
                      child: GestureDetector(
                        onTap: () => ref
                            .read(achievementsProvider.notifier)
                            .dismissToast(),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.s14,
                            vertical: AppSpacing.s10,
                          ),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: [
                                first.primaryColor.withValues(alpha: 0.34),
                                const Color(0xFF181428).withValues(alpha: 0.94),
                              ],
                            ),
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                            border: Border.all(
                              color: first.primaryColor.withValues(alpha: 0.65),
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: first.primaryColor.withValues(alpha: 0.25),
                                blurRadius: 18,
                                offset: const Offset(0, 6),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AchievementBadge(
                                definition: first,
                                unlocked: true,
                                size: 36,
                              ),
                              const SizedBox(width: AppSpacing.s12),
                              Flexible(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                    Text(
                                      subtitle,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
