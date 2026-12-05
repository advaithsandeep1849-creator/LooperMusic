import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

enum AchievementCategory {
  streak('Streak Milestones'),
  listeningTime('Listening Time'),
  moments('Listening Moments'),
  soundAndFeatures('Sound & Craft');

  const AchievementCategory(this.label);
  final String label;
}

enum AchievementTier {
  bronze,
  silver,
  gold,
  prismatic,
  obsidian,
}

enum AchievementId {
  // Streak Milestones
  streak3,
  streak7,
  streak30,
  streak90,
  streak100,
  streak365,
  // Listening Time
  hours1,
  hours24,
  hours100,
  hours500,
  hours1000,
  // Listening Moments
  nightOwl,
  earlyBird,
  onRepeat,
  centuryPlays,
  sceneHopper,
  // Sound, Style & Features
  pureLossless,
  waveRider,
  styleSwitcher,
  exactMood,
  personalDj,
  timeTraveler,
}

class AchievementDefinition {
  const AchievementDefinition({
    required this.id,
    required this.title,
    required this.description,
    required this.category,
    required this.tier,
    required this.icon,
    required this.primaryColor,
    required this.secondaryColor,
  });

  final AchievementId id;
  final String title;
  final String description;
  final AchievementCategory category;
  final AchievementTier tier;
  final IconData icon;
  final Color primaryColor;
  final Color secondaryColor;
}

const List<AchievementDefinition> kAllAchievements = [
  // ── Streak Milestones ───────────────────────────────────────────────────────
  AchievementDefinition(
    id: AchievementId.streak3,
    title: 'Spark',
    description: 'Listen for 3 consecutive days.',
    category: AchievementCategory.streak,
    tier: AchievementTier.bronze,
    icon: LucideIcons.flame,
    primaryColor: Color(0xFFFF8A4C),
    secondaryColor: Color(0xFFFF5E3A),
  ),
  AchievementDefinition(
    id: AchievementId.streak7,
    title: 'Weekly Ritual',
    description: 'Keep a 7-day listening streak alive.',
    category: AchievementCategory.streak,
    tier: AchievementTier.silver,
    icon: LucideIcons.calendarCheck,
    primaryColor: Color(0xFF4ECDC4),
    secondaryColor: Color(0xFF2B9EB3),
  ),
  AchievementDefinition(
    id: AchievementId.streak30,
    title: 'Moon Cycle',
    description: 'Reach a 30-day listening streak.',
    category: AchievementCategory.streak,
    tier: AchievementTier.gold,
    icon: LucideIcons.moonStar,
    primaryColor: Color(0xFFA78BFA),
    secondaryColor: Color(0xFF6366F1),
  ),
  AchievementDefinition(
    id: AchievementId.streak90,
    title: 'Quartermaster',
    description: 'Hit a 90-day listening streak.',
    category: AchievementCategory.streak,
    tier: AchievementTier.gold,
    icon: LucideIcons.compass,
    primaryColor: Color(0xFFF59E0B),
    secondaryColor: Color(0xFFEF4444),
  ),
  AchievementDefinition(
    id: AchievementId.streak100,
    title: 'Centurion',
    description: 'Listen every day for 100 days straight.',
    category: AchievementCategory.streak,
    tier: AchievementTier.prismatic,
    icon: LucideIcons.shield,
    primaryColor: Color(0xFFEC4899),
    secondaryColor: Color(0xFF8B5CF6),
  ),
  AchievementDefinition(
    id: AchievementId.streak365,
    title: 'Solar Orbit',
    description: 'A full 365-day year of music.',
    category: AchievementCategory.streak,
    tier: AchievementTier.obsidian,
    icon: LucideIcons.sun,
    primaryColor: Color(0xFFFACC15),
    secondaryColor: Color(0xFFF97316),
  ),

  // ── Total Listening Time ────────────────────────────────────────────────────
  AchievementDefinition(
    id: AchievementId.hours1,
    title: 'First Hour',
    description: 'Log 1 hour of total listening time.',
    category: AchievementCategory.listeningTime,
    tier: AchievementTier.bronze,
    icon: LucideIcons.hourglass,
    primaryColor: Color(0xFF38BDF8),
    secondaryColor: Color(0xFF0284C7),
  ),
  AchievementDefinition(
    id: AchievementId.hours24,
    title: 'Full Day',
    description: 'Reach 24 hours of total listening.',
    category: AchievementCategory.listeningTime,
    tier: AchievementTier.silver,
    icon: LucideIcons.clock,
    primaryColor: Color(0xFF34D399),
    secondaryColor: Color(0xFF059669),
  ),
  AchievementDefinition(
    id: AchievementId.hours100,
    title: 'Soundcheck 100',
    description: 'Surpass 100 hours of listening.',
    category: AchievementCategory.listeningTime,
    tier: AchievementTier.gold,
    icon: LucideIcons.headphones,
    primaryColor: Color(0xFFF472B6),
    secondaryColor: Color(0xFFDB2777),
  ),
  AchievementDefinition(
    id: AchievementId.hours500,
    title: 'Five Hundred',
    description: 'Reach 500 hours of total listening.',
    category: AchievementCategory.listeningTime,
    tier: AchievementTier.prismatic,
    icon: LucideIcons.radio,
    primaryColor: Color(0xFF818CF8),
    secondaryColor: Color(0xFF2CE6C8),
  ),
  AchievementDefinition(
    id: AchievementId.hours1000,
    title: 'Thousand-Hour Club',
    description: 'Cross 1,000 hours of pure music.',
    category: AchievementCategory.listeningTime,
    tier: AchievementTier.obsidian,
    icon: LucideIcons.crown,
    primaryColor: Color(0xFFFFD166),
    secondaryColor: Color(0xFFFF5E9C),
  ),

  // ── Listening Moments ───────────────────────────────────────────────────────
  AchievementDefinition(
    id: AchievementId.nightOwl,
    title: 'Night Owl',
    description: 'Play a track between midnight and 4 AM.',
    category: AchievementCategory.moments,
    tier: AchievementTier.bronze,
    icon: LucideIcons.moon,
    primaryColor: Color(0xFF6366F1),
    secondaryColor: Color(0xFF312E81),
  ),
  AchievementDefinition(
    id: AchievementId.earlyBird,
    title: 'Early Bird',
    description: 'Play a track between 5 AM and 8 AM.',
    category: AchievementCategory.moments,
    tier: AchievementTier.bronze,
    icon: LucideIcons.sunrise,
    primaryColor: Color(0xFFFBBF24),
    secondaryColor: Color(0xFFF97316),
  ),
  AchievementDefinition(
    id: AchievementId.onRepeat,
    title: 'On Repeat',
    description: 'Play the same track 5 times in one day.',
    category: AchievementCategory.moments,
    tier: AchievementTier.silver,
    icon: LucideIcons.repeat,
    primaryColor: Color(0xFFFB7185),
    secondaryColor: Color(0xFFE11D48),
  ),
  AchievementDefinition(
    id: AchievementId.centuryPlays,
    title: 'Century Plays',
    description: 'Hit 100 total plays in your history.',
    category: AchievementCategory.moments,
    tier: AchievementTier.silver,
    icon: LucideIcons.trophy,
    primaryColor: Color(0xFFC0E200),
    secondaryColor: Color(0xFF65A30D),
  ),
  AchievementDefinition(
    id: AchievementId.sceneHopper,
    title: 'Scene Hopper',
    description: 'Listen to 5 different artists in a single day.',
    category: AchievementCategory.moments,
    tier: AchievementTier.silver,
    icon: LucideIcons.shuffle,
    primaryColor: Color(0xFF2DD4BF),
    secondaryColor: Color(0xFF0D9488),
  ),

  // ── Sound, Style & Features ─────────────────────────────────────────────────
  AchievementDefinition(
    id: AchievementId.pureLossless,
    title: 'Pure Lossless',
    description: 'Download or play a FLAC track.',
    category: AchievementCategory.soundAndFeatures,
    tier: AchievementTier.gold,
    icon: LucideIcons.disc3,
    primaryColor: Color(0xFF22D3EE),
    secondaryColor: Color(0xFF3B82F6),
  ),
  AchievementDefinition(
    id: AchievementId.waveRider,
    title: 'Wave Rider',
    description: 'Try Glow Wave or Prism Wave on the progress bar.',
    category: AchievementCategory.soundAndFeatures,
    tier: AchievementTier.bronze,
    icon: LucideIcons.waves,
    primaryColor: Color(0xFF38BDF8),
    secondaryColor: Color(0xFFA855F7),
  ),
  AchievementDefinition(
    id: AchievementId.styleSwitcher,
    title: 'Style Switcher',
    description: 'Try 3 different Now Playing styles.',
    category: AchievementCategory.soundAndFeatures,
    tier: AchievementTier.silver,
    icon: LucideIcons.palette,
    primaryColor: Color(0xFFFF5E9C),
    secondaryColor: Color(0xFFFFB84D),
  ),
  AchievementDefinition(
    id: AchievementId.exactMood,
    title: 'Exact Mood',
    description: 'Play a custom multi-selected song queue.',
    category: AchievementCategory.soundAndFeatures,
    tier: AchievementTier.bronze,
    icon: LucideIcons.listChecks,
    primaryColor: Color(0xFFA3E635),
    secondaryColor: Color(0xFF10B981),
  ),
  AchievementDefinition(
    id: AchievementId.personalDj,
    title: 'Personal DJ',
    description: 'Create a mix with AI Mix.',
    category: AchievementCategory.soundAndFeatures,
    tier: AchievementTier.gold,
    icon: LucideIcons.sparkles,
    primaryColor: Color(0xFFC084FC),
    secondaryColor: Color(0xFFEC4899),
  ),
  AchievementDefinition(
    id: AchievementId.timeTraveler,
    title: 'Time Traveler',
    description: 'Open your Rewind Capsule.',
    category: AchievementCategory.soundAndFeatures,
    tier: AchievementTier.silver,
    icon: LucideIcons.orbit,
    primaryColor: Color(0xFF2CE6C8),
    secondaryColor: Color(0xFF7C5CFF),
  ),
];

AchievementDefinition achievementById(AchievementId id) {
  return kAllAchievements.firstWhere((a) => a.id == id);
}
