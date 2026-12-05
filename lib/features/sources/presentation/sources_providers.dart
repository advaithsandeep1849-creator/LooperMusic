import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/features/sources/data/source_registry.dart';
import 'package:looper_player/features/sources/domain/music_source.dart';
import 'package:looper_player/features/sources/domain/source_config.dart';

class SourceRegistryNotifier extends Notifier<List<SourceConfig>> {
  @override
  List<SourceConfig> build() {
    _init();
    return SourceRegistry.instance.configs;
  }

  Future<void> _init() async {
    final loaded = await SourceRegistry.instance.load();
    state = loaded;
  }

  Future<void> add(SourceConfig config, {String? secret}) async {
    await SourceRegistry.instance.add(config, secret: secret);
    state = SourceRegistry.instance.configs;
  }

  Future<void> update(SourceConfig config, {String? secret}) async {
    await SourceRegistry.instance.update(config, secret: secret);
    state = SourceRegistry.instance.configs;
  }

  Future<void> remove(String configId) async {
    await SourceRegistry.instance.remove(configId);
    state = SourceRegistry.instance.configs;
  }

  Future<void> reorder(int oldIndex, int newIndex) async {
    await SourceRegistry.instance.reorder(oldIndex, newIndex);
    state = SourceRegistry.instance.configs;
  }
}

final sourceRegistryProvider =
    NotifierProvider<SourceRegistryNotifier, List<SourceConfig>>(
      SourceRegistryNotifier.new,
    );

/// Fresh health check per source when the Sources screen opens (`02`).
final sourceHealthProvider = FutureProvider.autoDispose
    .family<SourceHealth, String>((ref, configId) async {
      final source = await SourceRegistry.instance.sourceFor(configId);
      if (source == null) {
        return const HealthRejected('Source not configured');
      }
      return source.health();
    });
