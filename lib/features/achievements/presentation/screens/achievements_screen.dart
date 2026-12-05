import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/motion/looper_scroll_physics.dart';
import 'package:looper_player/core/services/haptics/app_haptics.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/ui/android/widgets/premium_section.dart';
import 'package:looper_player/ui/widgets/common/setup_kit.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../domain/achievement_models.dart';
import '../achievements_notifier.dart';
import '../widgets/achievement_badge.dart';

class AchievementsScreen extends ConsumerWidget {
  const AchievementsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(achievementsProvider);
    final accent = Theme.of(context).colorScheme.primary;
    final pct = state.totalCount > 0
        ? (state.unlockedCount / state.totalCount).clamp(0.0, 1.0)
        : 0.0;

    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: SetupBackground(
        child: SafeArea(
          child: ListView(
            physics: const LooperScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s20,
              AppSpacing.s12,
              AppSpacing.s20,
              120,
            ),
            children: [
              Row(
                children: [
                  IconButton(
                    onPressed: () {
                      AppHaptics.light();
                      Navigator.of(context).pop();
                    },
                    icon: const Icon(LucideIcons.arrowLeft, color: Colors.white),
                  ),
                  const SizedBox(width: AppSpacing.s4),
                  Expanded(
                    child: Text(
                      'Secret Achievements',
                      style: AppFonts.jostStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.s12,
                      vertical: AppSpacing.s6,
                    ),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      border: Border.all(color: accent.withValues(alpha: 0.35)),
                    ),
                    child: Text(
                      '${state.unlockedCount} / ${state.totalCount}',
                      style: TextStyle(
                        color: accent,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.s16),
              PremiumSection(
                useExpanded: false,
                useBlur: true,
                forceBlur: true,
                padding: const EdgeInsets.all(AppSpacing.s16),
                borderRadius: BorderRadius.circular(AppRadius.xxxl),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Hidden Easter Eggs',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.s4),
                    const Text(
                      'Undiscovered quests stay veiled until you stumble upon them naturally.',
                      style: TextStyle(color: Colors.white60, fontSize: 12.5),
                    ),
                    const SizedBox(height: AppSpacing.s12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(AppRadius.pill),
                      child: LinearProgressIndicator(
                        value: pct,
                        minHeight: 7,
                        backgroundColor: Colors.white12,
                        valueColor: AlwaysStoppedAnimation<Color>(accent),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.s20),
              for (final category in AchievementCategory.values) ...[
                Padding(
                  padding: const EdgeInsets.only(
                    left: AppSpacing.s4,
                    bottom: AppSpacing.s10,
                  ),
                  child: Text(
                    category.label.toUpperCase(),
                    style: TextStyle(
                      color: accent,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.1,
                    ),
                  ),
                ),
                for (final def in kAllAchievements.where(
                  (a) => a.category == category,
                ))
                  _AchievementCard(
                    definition: def,
                    unlockedAt: state.unlocked[def.id],
                  ),
                const SizedBox(height: AppSpacing.s14),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _AchievementCard extends StatelessWidget {
  const _AchievementCard({
    required this.definition,
    required this.unlockedAt,
  });

  final AchievementDefinition definition;
  final DateTime? unlockedAt;

  @override
  Widget build(BuildContext context) {
    final unlocked = unlockedAt != null;
    final dateLabel = unlocked
        ? '${unlockedAt!.year}-${unlockedAt!.month.toString().padLeft(2, '0')}-${unlockedAt!.day.toString().padLeft(2, '0')}'
        : null;

    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.s10),
      padding: const EdgeInsets.all(AppSpacing.s14),
      decoration: BoxDecoration(
        gradient: unlocked
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  definition.primaryColor.withValues(alpha: 0.16),
                  definition.secondaryColor.withValues(alpha: 0.08),
                  Colors.white.withValues(alpha: 0.03),
                ],
              )
            : null,
        color: unlocked ? null : Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(AppRadius.xxl),
        border: Border.all(
          color: unlocked
              ? definition.primaryColor.withValues(alpha: 0.36)
              : Colors.white.withValues(alpha: 0.08),
        ),
      ),
      child: Row(
        children: [
          AchievementBadge(
            definition: definition,
            unlocked: unlocked,
            size: 50,
          ),
          const SizedBox(width: AppSpacing.s14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        unlocked ? definition.title : '??? Secret Quest',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: unlocked ? Colors.white : Colors.white54,
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (unlocked) ...[
                      const SizedBox(width: AppSpacing.s8),
                      AchievementTierPill(tier: definition.tier),
                    ],
                  ],
                ),
                const SizedBox(height: AppSpacing.s4),
                Text(
                  unlocked
                      ? definition.description
                      : 'Keep listening and exploring Looper to reveal this secret.',
                  style: TextStyle(
                    color: unlocked ? Colors.white70 : Colors.white38,
                    fontSize: 12,
                  ),
                ),
                if (dateLabel != null) ...[
                  const SizedBox(height: AppSpacing.s4),
                  Text(
                    'Unlocked $dateLabel',
                    style: const TextStyle(color: Colors.white38, fontSize: 10.5),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
