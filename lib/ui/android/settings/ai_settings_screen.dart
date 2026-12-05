import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/features/ai/data/ai_client.dart';
import 'package:looper_player/features/ai/data/ai_settings_store.dart';
import 'package:looper_player/features/ai/domain/ai_models.dart';
import 'package:looper_player/features/ai/presentation/ai_providers.dart';
import 'package:looper_player/features/library/presentation/providers/library/library_notifier.dart';
import 'package:looper_player/ui/android/widgets/premium_section.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

class AiSettingsScreen extends ConsumerStatefulWidget {
  const AiSettingsScreen({super.key});

  @override
  ConsumerState<AiSettingsScreen> createState() => _AiSettingsScreenState();
}

class _AiSettingsScreenState extends ConsumerState<AiSettingsScreen> {
  final _baseUrlController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _modelController = TextEditingController();

  AiProviderType _provider = AiProviderType.groq;
  bool _obscureKey = true;
  bool _loading = true;
  bool _testing = false;
  bool _fetchingModels = false;
  List<String> _fetchedModels = const [];
  String? _statusMessage;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    _loadInitial();
  }

  @override
  void dispose() {
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _modelController.dispose();
    super.dispose();
  }

  Future<void> _loadInitial() async {
    final store = AiSettingsStore.instance;
    final active = await store.getActiveProvider();
    await _loadProviderFields(active);
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _loadProviderFields(AiProviderType provider) async {
    final store = AiSettingsStore.instance;
    final cfg = await store.loadConfigFor(provider);
    final key = await store.getApiKey(provider);
    if (!mounted) return;
    setState(() {
      _provider = provider;
      _baseUrlController.text = cfg.baseUrl;
      _modelController.text = cfg.model;
      _apiKeyController.text = key;
      _fetchedModels = provider.presetModels;
      _statusMessage = null;
    });
  }

  Future<void> _save() async {
    final store = AiSettingsStore.instance;
    await store.setActiveProvider(_provider);
    await store.setBaseUrl(_provider, _baseUrlController.text);
    await store.setModel(_provider, _modelController.text);
    await store.setApiKey(_provider, _apiKeyController.text);
    ref.invalidate(aiConfigProvider);
    if (!mounted) return;
    setState(() {
      _statusIsError = false;
      _statusMessage = 'Saved ${_provider.displayName} settings.';
    });
  }

  Future<void> _testConnection() async {
    if (_modelController.text.trim().isEmpty) {
      setState(() {
        _statusIsError = true;
        _statusMessage = 'Enter or fetch a model name first.';
      });
      return;
    }
    await _save();
    setState(() {
      _testing = true;
      _statusMessage = null;
    });
    try {
      final cfg = AiProviderConfig(
        provider: _provider,
        model: _modelController.text.trim(),
        baseUrl: _baseUrlController.text.trim(),
        hasApiKey: _apiKeyController.text.trim().isNotEmpty,
      );
      final client = AiClientFactory.create(
        config: cfg,
        apiKey: _apiKeyController.text.trim(),
      );
      final msg = await client.testConnection();
      if (!mounted) return;
      setState(() {
        _testing = false;
        _statusIsError = false;
        _statusMessage = msg;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _testing = false;
        _statusIsError = true;
        _statusMessage = e.toString();
      });
    }
  }

  Future<void> _fetchModels() async {
    setState(() {
      _fetchingModels = true;
      _statusMessage = null;
    });
    try {
      final cfg = AiProviderConfig(
        provider: _provider,
        model: _modelController.text.trim(),
        baseUrl: _baseUrlController.text.trim(),
        hasApiKey: _apiKeyController.text.trim().isNotEmpty,
      );
      final client = AiClientFactory.create(
        config: cfg,
        apiKey: _apiKeyController.text.trim(),
      );
      final models = await client.fetchAvailableModels();
      if (!mounted) return;
      setState(() {
        _fetchingModels = false;
        _fetchedModels = models;
        if (models.isNotEmpty && !models.contains(_modelController.text.trim())) {
          _modelController.text = models.first;
        }
        _statusIsError = false;
        _statusMessage = 'Loaded ${models.length} models.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fetchingModels = false;
        _statusIsError = true;
        _statusMessage = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final tagStats = ref.watch(aiTaggedCountProvider);
    final analysisState = ref.watch(aiLibraryAnalysisProvider);
    final allSongs = ref.watch(libraryProvider.select((s) => s.songs));

    return Scaffold(
      backgroundColor: const Color(0xFF0B0B10),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('AI Mix & BYOK Settings'),
      ),
      body: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              accent.withValues(alpha: 0.16),
              const Color(0xFF0E0E14),
            ],
          ),
        ),
        child: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.all(16),
              children: [
                PremiumSection(
                  useExpanded: false,
                  useBlur: true,
                  forceBlur: true,
                  padding: const EdgeInsets.all(16),
                  borderRadius: BorderRadius.circular(24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                const Text(
                  'AI Provider (Bring Your Own Key)',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<AiProviderType>(
                  key: ValueKey(_provider),
                  initialValue: _provider,
                  dropdownColor: AppColors.grey1D,
                  style: const TextStyle(color: Colors.white),
                  decoration: _fieldDecoration('Provider'),
                  items: [
                    for (final p in AiProviderType.values)
                      DropdownMenuItem(value: p, child: Text(p.displayName)),
                  ],
                  onChanged: (p) {
                    if (p != null) _loadProviderFields(p);
                  },
                ),
                const SizedBox(height: 12),

                if (_provider.hasCustomUrl) ...[
                  TextField(
                    controller: _baseUrlController,
                    style: const TextStyle(color: Colors.white),
                    decoration: _fieldDecoration(
                      _provider == AiProviderType.ollama
                          ? 'Ollama URL (e.g. http://192.168.1.100:11434)'
                          : 'Base URL (e.g. http://localhost:8000/v1)',
                    ),
                  ),
                  const SizedBox(height: 12),
                ],

                TextField(
                  controller: _apiKeyController,
                  obscureText: _obscureKey,
                  style: const TextStyle(color: Colors.white),
                  decoration: _fieldDecoration(
                    _provider.requiresApiKey
                        ? 'API Key (stored securely on device)'
                        : 'API Key (optional for local Ollama/Custom)',
                  ).copyWith(
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscureKey ? LucideIcons.eye : LucideIcons.eyeOff,
                        color: Colors.white54,
                        size: 18,
                      ),
                      onPressed: () =>
                          setState(() => _obscureKey = !_obscureKey),
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _modelController,
                        style: const TextStyle(color: Colors.white),
                        decoration: _fieldDecoration('Model Name'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: _fetchingModels ? null : _fetchModels,
                      icon: _fetchingModels
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(LucideIcons.refreshCw, size: 15),
                      label: const Text('Models'),
                    ),
                  ],
                ),
                if (_fetchedModels.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final m in _fetchedModels.take(8))
                        ChoiceChip(
                          label: Text(
                            m,
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          selected: _modelController.text.trim() == m,
                          onSelected: (_) =>
                              setState(() => _modelController.text = m),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 14),

                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _testing ? null : _testConnection,
                        icon: _testing
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(LucideIcons.plug, size: 16),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text('Test Connection', maxLines: 1),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _save,
                        style: FilledButton.styleFrom(
                          backgroundColor: accent,
                          foregroundColor: Colors.black,
                        ),
                        icon: const Icon(LucideIcons.check, size: 16),
                        label: const FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            'Save',
                            maxLines: 1,
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),

                if (_statusMessage != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _statusMessage!,
                    style: TextStyle(
                      color: _statusIsError
                          ? Colors.redAccent
                          : Colors.greenAccent,
                      fontSize: 12.5,
                    ),
                  ),
                ],

                    ],
                  ),
                ),

                const Divider(height: 24, color: Colors.transparent),

                PremiumSection(
                  useExpanded: false,
                  useBlur: true,
                  forceBlur: true,
                  padding: const EdgeInsets.all(16),
                  borderRadius: BorderRadius.circular(24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                const Text(
                  'Offline Library AI Index',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Pre-analyzes your offline songs in batches (subgenre, energy 0–100%, mood) so prompts like "only phonks" or "energetic" work accurately and fast.',
                  style: TextStyle(color: Colors.white60, fontSize: 12.5),
                ),
                const SizedBox(height: 12),

                tagStats.when(
                  data: (stats) => Text(
                    'Indexed: ${stats.tagged} / ${stats.total} offline songs',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  loading: () => const SizedBox.shrink(),
                  error: (_, _) => const SizedBox.shrink(),
                ),
                const SizedBox(height: 10),

                if (analysisState.isRunning) ...[
                  LinearProgressIndicator(
                    value: analysisState.total > 0
                        ? analysisState.completed / analysisState.total
                        : null,
                    color: accent,
                    backgroundColor: Colors.white12,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Analyzing ${analysisState.completed} / ${analysisState.total}...',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () =>
                        ref.read(aiLibraryAnalysisProvider.notifier).cancel(),
                    icon: const Icon(LucideIcons.square, size: 15),
                    label: const Text('Pause Analysis'),
                  ),
                ] else ...[
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () async {
                            await _save();
                            await ref
                                .read(aiLibraryAnalysisProvider.notifier)
                                .analyzeOfflineLibrary(allSongs);
                          },
                          style: FilledButton.styleFrom(
                            backgroundColor: accent,
                            foregroundColor: Colors.black,
                          ),
                          icon: const Icon(LucideIcons.sparkles, size: 16),
                          label: const Text(
                            'Analyze Offline Library',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: 'Clear AI Tag Cache',
                        onPressed: () async {
                          await AiSettingsStore.instance.clearSongTags();
                          ref.invalidate(aiTaggedCountProvider);
                          if (!mounted) return;
                          setState(() {
                            _statusIsError = false;
                            _statusMessage = 'Cleared cached song AI tags.';
                          });
                        },
                        icon: const Icon(
                          LucideIcons.trash2,
                          color: Colors.white54,
                        ),
                      ),
                    ],
                  ),
                ],
                if (analysisState.error != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    analysisState.error!,
                    style: const TextStyle(
                      color: Colors.redAccent,
                      fontSize: 12.5,
                    ),
                  ),
                ] else if (analysisState.lastResultMessage != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    analysisState.lastResultMessage!,
                    style: const TextStyle(
                      color: Colors.greenAccent,
                      fontSize: 12.5,
                    ),
                  ),
                ],
                    ],
                  ),
                ),
              ],
            ),
      ),
    );
  }

  InputDecoration _fieldDecoration(String label) {
    return InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(color: Colors.white60, fontSize: 13),
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.06),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
    );
  }
}
