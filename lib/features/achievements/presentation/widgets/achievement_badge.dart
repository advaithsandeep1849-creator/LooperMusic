import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../domain/achievement_models.dart';

class AchievementBadge extends StatelessWidget {
  const AchievementBadge({
    super.key,
    required this.definition,
    required this.unlocked,
    this.size = 54,
  });

  final AchievementDefinition definition;
  final bool unlocked;
  final double size;

  List<Color> _ringColors() {
    switch (definition.tier) {
      case AchievementTier.bronze:
        return [const Color(0xFFCD7F32), const Color(0xFF8C4A1F)];
      case AchievementTier.silver:
        return [const Color(0xFFE2E8F0), const Color(0xFF94A3B8)];
      case AchievementTier.gold:
        return [const Color(0xFFFDE047), const Color(0xFFF59E0B)];
      case AchievementTier.prismatic:
        return [
          const Color(0xFFFF5E9C),
          const Color(0xFF7C5CFF),
          const Color(0xFF2CE6C8),
        ];
      case AchievementTier.obsidian:
        return [
          const Color(0xFFFFD166),
          const Color(0xFFFF5E9C),
          const Color(0xFF38BDF8),
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!unlocked) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withValues(alpha: 0.05),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.12),
            width: 1.5,
          ),
        ),
        child: Icon(
          LucideIcons.lock,
          size: size * 0.36,
          color: Colors.white30,
        ),
      );
    }

    final ring = _ringColors();
    return Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: ring,
        ),
        boxShadow: [
          BoxShadow(
            color: definition.primaryColor.withValues(alpha: 0.35),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Container(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              definition.primaryColor.withValues(alpha: 0.92),
              definition.secondaryColor.withValues(alpha: 0.95),
            ],
          ),
          border: Border.all(
            color: Colors.black.withValues(alpha: 0.35),
            width: 1.5,
          ),
        ),
        child: Center(
          child: Icon(
            definition.icon,
            size: size * 0.44,
            color: Colors.white,
          ),
        ),
      ),
    );
  }
}

class AchievementTierPill extends StatelessWidget {
  const AchievementTierPill({super.key, required this.tier});

  final AchievementTier tier;

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (tier) {
      AchievementTier.bronze => ('BRONZE', const Color(0xFFCD7F32)),
      AchievementTier.silver => ('SILVER', const Color(0xFFCBD5E1)),
      AchievementTier.gold => ('GOLD', const Color(0xFFFBBF24)),
      AchievementTier.prismatic => ('PRISM', const Color(0xFFEC4899)),
      AchievementTier.obsidian => ('MYTHIC', const Color(0xFF2CE6C8)),
    };

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s8,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 9.5,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.8,
        ),
      ),
    );
  }
}
