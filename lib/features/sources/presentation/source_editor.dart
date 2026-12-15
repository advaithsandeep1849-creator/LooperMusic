import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/online/data/online_settings.dart';
import 'package:looper_player/features/online/presentation/online_providers.dart';
import 'package:looper_player/features/sources/data/addon/addon_client.dart';
import 'package:looper_player/features/sources/data/addon/addon_models.dart';
import 'package:looper_player/features/sources/data/jellyfin/jellyfin_api.dart';
import 'package:looper_player/features/sources/data/source_registry.dart';
import 'package:looper_player/features/sources/data/subsonic/subsonic_api.dart';
import 'package:looper_player/features/sources/data/url_policy.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';
import 'package:looper_player/features/sources/presentation/sources_providers.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

class SourceEditorSheet extends ConsumerStatefulWidget {
  const SourceEditorSheet({super.key, this.existing});

  final SourceConfig? existing;

  @override
  ConsumerState<SourceEditorSheet> createState() => _SourceEditorSheetState();
}

class _SourceEditorSheetState extends ConsumerState<SourceEditorSheet> {
  late SourceKind _kind;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _secretCtrl;
  late final TextEditingController _labelCtrl;

  AddonPolicy? _testedPolicy;
  String? _pickedQuality;
  bool _testing = false;
  bool _saving = false;
  String? _testStatus;
  bool _testOk = false;
  String? _urlWarning;

  bool get _isEditing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _kind = e?.kind ?? SourceKind.subsonic;
    _urlCtrl = TextEditingController(text: e?.baseUrl ?? '');
    _userCtrl = TextEditingController(text: e?.username ?? '');
    _secretCtrl = TextEditingController();
    _labelCtrl = TextEditingController(text: e?.label ?? '');
    _testedPolicy = e?.policy;
    _pickedQuality = e?.pickedQuality;
    _urlCtrl.addListener(_checkUrl);
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _userCtrl.dispose();
    _secretCtrl.dispose();
    _labelCtrl.dispose();
    super.dispose();
  }

  void _checkUrl() {
    final raw = _urlCtrl.text.trim();
    if (raw.isEmpty) {
      if (_urlWarning != null) setState(() => _urlWarning = null);
      return;
    }
    final check = UrlPolicy.validate(
      _kind == SourceKind.addon ? AddonClient.normalizeBase(raw) : raw,
    );
    final next = !check.allowed
        ? check.error
        : (check.isLanCleartext ? 'Unencrypted HTTP on local network' : null);
    if (next != _urlWarning) setState(() => _urlWarning = next);
  }

  Future<void> _test() async {
    final rawUrl = _urlCtrl.text.trim();
    final base = _kind == SourceKind.addon
        ? AddonClient.normalizeBase(rawUrl)
        : rawUrl.replaceAll(RegExp(r'/+$'), '');
    final check = UrlPolicy.validate(base);
    if (!check.allowed) {
      setState(() {
        _testOk = false;
        _testStatus = check.error ?? 'Invalid URL';
      });
      return;
    }

    setState(() {
      _testing = true;
      _testStatus = null;
    });

    try {
      switch (_kind) {
        case SourceKind.addon:
          final client = AddonClient(baseUrl: base);
          final policy = await client.fetchManifest(forceRefresh: true);
          if (policy.bitchordAuth) {
            setState(() {
              _testOk = false;
              _testedPolicy = policy;
              _testStatus = 'Only works with the BitChord app';
            });
            return;
          }
          if (policy.hasManifest &&
              policy.resources.isNotEmpty &&
              !policy.resources.contains('search')) {
            setState(() {
              _testOk = false;
              _testedPolicy = policy;
              _testStatus = "This addon can't search";
            });
            return;
          }
          await client.search('music');
          final name = policy.name?.isNotEmpty == true
              ? policy.name!
              : Uri.parse(base).host;
          final ver = policy.version?.isNotEmpty == true
              ? ' v${policy.version}'
              : '';
          setState(() {
            _testedPolicy = policy;
            _testOk = true;
            _testStatus = policy.hasManifest
                ? '$name$ver · search works'
                : 'No manifest · search works';
            if (_labelCtrl.text.trim().isEmpty && policy.name != null) {
              _labelCtrl.text = policy.name!;
            }
          });
        case SourceKind.subsonic:
          final api = SubsonicApi(
            baseUrl: base,
            username: _userCtrl.text.trim(),
            secret: _secretCtrl.text,
            isApiKey:
                _userCtrl.text.trim().isEmpty && _secretCtrl.text.isNotEmpty,
          );
          final health = await api.ping();
          setState(() {
            _testOk = health is HealthOk;
            _testStatus = switch (health) {
              HealthOk(:final detail) =>
                detail != null ? 'Connected · $detail' : 'Connected',
              HealthRejected(:final reason) => reason,
              HealthUnreachable(:final reason) => reason,
            };
          });
        case SourceKind.jellyfin:
          final token = await JellyfinApi.authenticate(
            baseUrl: base,
            username: _userCtrl.text.trim(),
            password: _secretCtrl.text,
          );
          final health = await JellyfinApi(
            baseUrl: base,
            accessToken: token,
          ).ping();
          setState(() {
            _testOk = health is HealthOk;
            _testStatus = switch (health) {
              HealthOk(:final detail) =>
                detail != null ? 'Connected · $detail' : 'Connected',
              HealthRejected(:final reason) => reason,
              HealthUnreachable(:final reason) => reason,
            };
          });
        case SourceKind.youtube || SourceKind.jiosaavn || SourceKind.monochrome:
          break;
      }
    } on BitChordOnlyException {
      setState(() {
        _testOk = false;
        _testStatus = 'Only works with the BitChord app';
      });
    } catch (e) {
      setState(() {
        _testOk = false;
        _testStatus = e.toString();
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    final rawUrl = _urlCtrl.text.trim();
    final fullUrl = _kind == SourceKind.addon
        ? AddonClient.normalizeBase(rawUrl)
        : rawUrl.replaceAll(RegExp(r'/+$'), '');
    final check = UrlPolicy.validate(fullUrl);
    if (!check.allowed) {
      setState(() {
        _testOk = false;
        _testStatus = check.error ?? 'Invalid URL';
      });
      return;
    }

    if (_kind == SourceKind.addon &&
        !OnlineSettingsNotifier.current.disclaimerAccepted) {
      await ref
          .read(onlineSettingsProvider.notifier)
          .update((s) => s.copyWith(disclaimerAccepted: true));
    }

    setState(() => _saving = true);
    try {
      final id = widget.existing?.id ?? SourceRegistry.generateId();
      final origin = _kind == SourceKind.addon
          ? UrlPolicy.originOf(fullUrl)
          : fullUrl;
      final label = _labelCtrl.text.trim().isNotEmpty
          ? _labelCtrl.text.trim()
          : (_testedPolicy?.name?.isNotEmpty == true
                ? _testedPolicy!.name!
                : Uri.parse(fullUrl).host);

      String? secret;
      if (_kind == SourceKind.addon) {
        // Keep full URL (with token path/query) in the sealed secret store;
        // SourceConfig only keeps origin.
        if (fullUrl != origin) {
          secret = fullUrl;
        }
      } else if (_kind == SourceKind.jellyfin) {
        if (_secretCtrl.text.isNotEmpty) {
          secret = await JellyfinApi.authenticate(
            baseUrl: fullUrl,
            username: _userCtrl.text.trim(),
            password: _secretCtrl.text,
          );
        }
      } else if (_kind == SourceKind.subsonic) {
        if (_secretCtrl.text.isNotEmpty) {
          secret = _secretCtrl.text;
        }
      }

      final cfg = SourceConfig(
        id: id,
        kind: _kind,
        label: label,
        baseUrl: origin,
        username: _userCtrl.text.trim().isEmpty ? null : _userCtrl.text.trim(),
        secretRef: widget.existing?.secretRef,
        enabled: widget.existing?.enabled ?? true,
        pickedQuality: _pickedQuality,
        policy: _testedPolicy ?? widget.existing?.policy,
      );

      final notifier = ref.read(sourceRegistryProvider.notifier);
      if (_isEditing) {
        await notifier.update(cfg, secret: secret);
      } else {
        await notifier.add(cfg, secret: secret);
      }
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _testOk = false;
          _testStatus = e.toString();
        });
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final qualityOptions =
        _testedPolicy?.settings
            .where((s) => s.key == 'quality')
            .firstOrNull
            ?.options ??
        const <AddonOption>[];

    return Scaffold(
      backgroundColor: AppColors.grey0A,
      appBar: AppBar(
        backgroundColor: AppColors.grey0A,
        title: Text(
          _isEditing ? 'Edit source' : 'Add a source',
          style: AppFonts.settingsStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          if (_isEditing)
            IconButton(
              icon: const Icon(LucideIcons.trash2, color: Colors.redAccent),
              onPressed: () async {
                await ref
                    .read(sourceRegistryProvider.notifier)
                    .remove(widget.existing!.id);
                if (context.mounted) Navigator.pop(context);
              },
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(AppSpacing.s16),
        children: [
          if (!_isEditing) ...[
            SegmentedButton<SourceKind>(
              segments: const [
                ButtonSegment(
                  value: SourceKind.subsonic,
                  label: Text('Subsonic'),
                ),
                ButtonSegment(value: SourceKind.addon, label: Text('Addon')),
                ButtonSegment(
                  value: SourceKind.jellyfin,
                  label: Text('Jellyfin'),
                ),
              ],
              selected: {_kind},
              onSelectionChanged: (s) {
                setState(() {
                  _kind = s.first;
                  _testStatus = null;
                });
                _checkUrl();
              },
            ),
            const SizedBox(height: AppSpacing.s16),
          ],
          if (_kind == SourceKind.addon) ...[
            Container(
              padding: const EdgeInsets.all(AppSpacing.s12),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(AppRadius.lg),
              ),
              child: Text(
                'Looper does not provide or check addons. Only add addons you trust and that have the rights to the music they serve.',
                style: AppFonts.settingsStyle(
                  color: Colors.white70,
                  fontSize: 12,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.s16),
          ],
          TextField(
            controller: _urlCtrl,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              labelText: _kind == SourceKind.addon
                  ? 'Addon link'
                  : 'Server URL',
              hintText: _kind == SourceKind.addon
                  ? 'https://example.org/manifest.json'
                  : 'https://music.example.com',
              labelStyle: const TextStyle(color: Colors.white70),
              hintStyle: const TextStyle(color: Colors.white30),
              border: const OutlineInputBorder(),
              helperText: _urlWarning,
              helperStyle: const TextStyle(color: Colors.amberAccent),
            ),
            keyboardType: TextInputType.url,
          ),
          if (_kind != SourceKind.addon) ...[
            const SizedBox(height: AppSpacing.s12),
            TextField(
              controller: _userCtrl,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                labelText: _kind == SourceKind.subsonic
                    ? 'Username (leave empty for API key)'
                    : 'Username',
                labelStyle: const TextStyle(color: Colors.white70),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: AppSpacing.s12),
            TextField(
              controller: _secretCtrl,
              obscureText: true,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                labelText: _isEditing
                    ? 'Password / token (leave blank to keep)'
                    : (_kind == SourceKind.subsonic
                          ? 'Password or API key'
                          : 'Password'),
                labelStyle: const TextStyle(color: Colors.white70),
                border: const OutlineInputBorder(),
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.s12),
          TextField(
            controller: _labelCtrl,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              labelText: 'Name (optional)',
              labelStyle: TextStyle(color: Colors.white70),
              border: OutlineInputBorder(),
            ),
          ),
          if (_kind == SourceKind.addon && qualityOptions.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.s12),
            DropdownButtonFormField<String>(
              initialValue: qualityOptions.any((o) => o.value == _pickedQuality)
                  ? _pickedQuality
                  : qualityOptions.first.value,
              dropdownColor: AppColors.grey1A,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                labelText: 'Quality',
                labelStyle: TextStyle(color: Colors.white70),
                border: OutlineInputBorder(),
              ),
              items: [
                for (final o in qualityOptions)
                  DropdownMenuItem(value: o.value, child: Text(o.label)),
              ],
              onChanged: (v) => setState(() => _pickedQuality = v),
            ),
          ],
          const SizedBox(height: AppSpacing.s16),
          if (_testStatus != null)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.s12),
              child: Text(
                _testStatus!,
                style: AppFonts.settingsStyle(
                  color: _testOk ? Colors.greenAccent : Colors.orangeAccent,
                  fontSize: 13,
                ),
              ),
            ),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _testing || _saving ? null : _test,
                  child: _testing
                      ? const SizedBox(
                          width: AppSpacing.s16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Test'),
                ),
              ),
              const SizedBox(width: AppSpacing.s12),
              Expanded(
                child: FilledButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: AppSpacing.s16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Save'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
