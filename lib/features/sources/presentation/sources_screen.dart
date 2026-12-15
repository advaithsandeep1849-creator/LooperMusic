import 'package:flutter/material.dart';
import 'package:looper_player/core/motion/app_routes.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/sources/data/source_registry.dart';
import 'package:looper_player/features/sources/data/source_settings.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/presentation/source_editor.dart';
import 'package:looper_player/features/sources/presentation/sources_providers.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

class SourcesScreen extends ConsumerWidget {
  const SourcesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final configs = ref.watch(sourceRegistryProvider);
    final settings = ref.watch(sourceSettingsProvider);
    final hasLosslessAbove = SourceRegistry.instance.hasBetterAboveYouTube;

    return Scaffold(
      backgroundColor: AppColors.grey0A,
      appBar: AppBar(
        backgroundColor: AppColors.grey0A,
        title: Text(
          'Sources',
          style: AppFonts.settingsStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: AppSpacing.s32),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s16,
              AppSpacing.s8,
              AppSpacing.s16,
              AppSpacing.s8,
            ),
            child: Text(
              'Tried in this order. Drag to reorder.',
              style: AppFonts.settingsStyle(
                color: Colors.white54,
                fontSize: 12,
              ),
            ),
          ),
          ReorderableListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: configs.length,
            onReorder: (oldIndex, newIndex) {
              ref
                  .read(sourceRegistryProvider.notifier)
                  .reorder(oldIndex, newIndex);
            },
            itemBuilder: (context, index) {
              final cfg = configs[index];
              return _SourceRow(key: ValueKey(cfg.id), config: cfg);
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s16,
              AppSpacing.s12,
              AppSpacing.s16,
              AppSpacing.s20,
            ),
            child: OutlinedButton.icon(
              icon: const Icon(LucideIcons.plus, size: 18),
              label: const Text('Add a source'),
              onPressed: () {
                Navigator.of(
                  context,
                ).push(riseRoute<void>(const SourceEditorSheet()));
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s16,
              AppSpacing.s8,
              AppSpacing.s16,
              AppSpacing.s4,
            ),
            child: Text(
              'Lossless streaming',
              style: AppFonts.settingsStyle(
                color: Colors.white70,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          _QualityPickerTile(
            title: 'Wi-Fi',
            value: settings.qualityWifi,
            onChanged: (q) => ref
                .read(sourceSettingsProvider.notifier)
                .update(settings.copyWith(qualityWifi: q)),
          ),
          _QualityPickerTile(
            title: 'Mobile data',
            subtitle: settings.qualityMobile == SourceQuality.lossless
                ? 'Lossless uses about 30–120 MB per song'
                : null,
            value: settings.qualityMobile,
            onChanged: (q) => ref
                .read(sourceSettingsProvider.notifier)
                .update(settings.copyWith(qualityMobile: q)),
          ),
          SwitchListTile(
            title: Text(
              'Lossless only on lossless outputs',
              style: AppFonts.settingsStyle(color: Colors.white),
            ),
            subtitle: Text(
              'Skip FLAC over the speaker and plain Bluetooth',
              style: AppFonts.settingsStyle(
                color: Colors.white54,
                fontSize: 12,
              ),
            ),
            value: settings.losslessOnlyOnLosslessOutputs,
            onChanged: (v) => ref
                .read(sourceSettingsProvider.notifier)
                .update(settings.copyWith(losslessOnlyOnLosslessOutputs: v)),
          ),
          if (hasLosslessAbove)
            SwitchListTile(
              title: Text(
                'Play YouTube songs from your sources',
                style: AppFonts.settingsStyle(color: Colors.white),
              ),
              subtitle: Text(
                'When a source above YouTube has the same recording in better quality',
                style: AppFonts.settingsStyle(
                  color: Colors.white54,
                  fontSize: 12,
                ),
              ),
              value: settings.substituteYoutube,
              onChanged: (v) => ref
                  .read(sourceSettingsProvider.notifier)
                  .update(settings.copyWith(substituteYoutube: v)),
            ),
        ],
      ),
    );
  }
}

class _SourceRow extends ConsumerWidget {
  const _SourceRow({super.key, required this.config});

  final SourceConfig config;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final healthAsync = ref.watch(sourceHealthProvider(config.id));
    final host = Uri.tryParse(config.baseUrl)?.host ?? '';
    final subtitle = config.isYouTube
        ? 'Built in'
        : config.kind == SourceKind.jiosaavn
        ? 'Built in · up to 320 kbps AAC'
        : config.kind == SourceKind.monochrome
        ? 'Built in · Lossless FLAC'
        : [
            if (host.isNotEmpty) host,
            config.kind.name,
            if (config.policy?.version != null) 'v${config.policy!.version}',
          ].join(' · ');

    return ListTile(
      leading: const Icon(LucideIcons.gripVertical, color: Colors.white38),
      title: Text(
        config.label,
        style: AppFonts.settingsStyle(
          color: config.enabled ? Colors.white : Colors.white38,
          fontWeight: FontWeight.w500,
        ),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            subtitle,
            style: AppFonts.settingsStyle(color: Colors.white54, fontSize: 12),
          ),
          healthAsync.when(
            data: (h) {
              final (color, text) = switch (h) {
                HealthOk(:final detail) => (Colors.greenAccent, detail ?? 'OK'),
                HealthUnreachable(:final reason) => (
                  Colors.grey,
                  'Down (will retry): $reason',
                ),
                HealthRejected(:final reason) => (Colors.redAccent, reason),
              };
              return Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppFonts.settingsStyle(color: color, fontSize: 11),
              );
            },
            loading: () => Text(
              'Checking…',
              style: AppFonts.settingsStyle(
                color: Colors.white38,
                fontSize: 11,
              ),
            ),
            error: (_, _) => const SizedBox.shrink(),
          ),
        ],
      ),
      trailing: config.isYouTube
          ? null
          : Switch(
              value: config.enabled,
              onChanged: (v) {
                ref
                    .read(sourceRegistryProvider.notifier)
                    .update(config.copyWith(enabled: v));
              },
            ),
      onTap: config.isBuiltIn
          ? null
          : () {
              Navigator.of(
                context,
              ).push(riseRoute<void>(SourceEditorSheet(existing: config)));
            },
    );
  }
}

class _QualityPickerTile extends StatelessWidget {
  const _QualityPickerTile({
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final SourceQuality value;
  final ValueChanged<SourceQuality> onChanged;

  static String _label(SourceQuality q) => switch (q) {
    SourceQuality.lossless => 'Lossless',
    SourceQuality.high => 'High',
    SourceQuality.low => 'Low',
  };

  @override
  Widget build(BuildContext context) {
    return ListTile(
      title: Text(title, style: AppFonts.settingsStyle(color: Colors.white)),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle!,
              style: AppFonts.settingsStyle(
                color: Colors.white54,
                fontSize: 12,
              ),
            ),
      trailing: DropdownButton<SourceQuality>(
        value: value,
        dropdownColor: AppColors.grey1A,
        style: AppFonts.settingsStyle(color: Colors.white70),
        underline: const SizedBox.shrink(),
        items: [
          for (final q in SourceQuality.values)
            DropdownMenuItem(value: q, child: Text(_label(q))),
        ],
        onChanged: (q) {
          if (q != null) onChanged(q);
        },
      ),
    );
  }
}
