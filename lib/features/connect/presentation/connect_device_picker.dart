import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:looper_player/core/providers/navigation_provider.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/features/settings/presentation/widgets/settings_widgets.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../connect_discovery_service.dart';
import '../connect_runtime.dart';
import 'connect_ui.dart';
import 'connect_pill.dart';

/// Rebuilds [builder] when a Connect session starts, ends or changes device.
/// `label` names the Connect button for screen readers and tooltips.
class ConnectStatusBuilder extends StatelessWidget {
  const ConnectStatusBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, bool active, String label)
  builder;

  @override
  Widget build(BuildContext context) {
    final runtime = ConnectRuntime.instance;
    return ListenableBuilder(
      listenable: runtime,
      builder: (context, _) => builder(
        context,
        runtime.hasActiveSession,
        'Looper Connect · '
        '${runtime.isControllingRemote ? runtime.activeDeviceName : 'Devices'}',
      ),
    );
  }
}

class ConnectDevicePickerButton extends StatelessWidget {
  const ConnectDevicePickerButton({
    super.key,
    this.iconOnly = false,
    this.color,
    this.inactiveColor,
    this.iconSize,
  });

  final bool iconOnly;
  final Color? color;
  final Color? inactiveColor;
  final double? iconSize;

  @override
  Widget build(BuildContext context) {
    final runtime = ConnectRuntime.instance;
    return ListenableBuilder(
      listenable: runtime,
      builder: (context, _) {
        final remote = runtime.isControllingRemote;
        final active = runtime.hasActiveSession;
        final label = remote ? runtime.activeDeviceName : 'Devices';
        final iconColor = active
            ? (color ?? Theme.of(context).colorScheme.primary)
            : (inactiveColor ?? color);
        final icon = Icon(
          LucideIcons.radio,
          size: iconSize,
          color: iconColor,
        );
        if (iconOnly) {
          return IconButton(
            tooltip: 'Looper Connect · $label',
            onPressed: () => showConnectDevicePicker(context),
            icon: icon,
          );
        }
        return OutlinedButton.icon(
          onPressed: () => showConnectDevicePicker(context),
          icon: icon,
          label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        );
      },
    );
  }
}

Future<void> showConnectDevicePicker(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => const _ConnectDevicePickerSheet(),
    );

class _ConnectDevicePickerSheet extends ConsumerStatefulWidget {
  const _ConnectDevicePickerSheet();

  @override
  ConsumerState<_ConnectDevicePickerSheet> createState() =>
      _ConnectDevicePickerSheetState();
}

class _ConnectDevicePickerSheetState
    extends ConsumerState<_ConnectDevicePickerSheet> {
  final ConnectRuntime _runtime = ConnectRuntime.instance;
  String? _error;
  bool _discovering = true;
  bool _connecting = false;
  bool _holdingDiscovery = false;
  Timer? _scanTimer;

  @override
  void initState() {
    super.initState();
    unawaited(_startLiveDiscovery());
  }

  @override
  void dispose() {
    _releaseDiscovery();
    super.dispose();
  }

  void _releaseDiscovery() {
    _scanTimer?.cancel();
    if (!_holdingDiscovery) return;
    _holdingDiscovery = false;
    unawaited(_runtime.discovery.stopDiscovery());
  }

  Future<void> _startLiveDiscovery() async {
    await _runtime.refreshAvailableTargets();
    if (!_runtime.isEnabled) {
      if (mounted) setState(() => _discovering = false);
      return;
    }
    if (!_holdingDiscovery) {
      try {
        _holdingDiscovery = true;
        _scanTimer = Timer(
          ConnectDiscoveryService.screenScanTime,
          _releaseDiscovery,
        );
        await _runtime.discovery.startDiscovery(onPeerFound: (_) {});
      } catch (error) {
        _scanTimer?.cancel();
        _holdingDiscovery = false;
        if (mounted) {
          setState(() {
            _discovering = false;
            _error = 'Discovery failed: $error';
          });
        }
        return;
      }
    }
    await _discover();
  }

  Future<void> _discover() async {
    if (!_runtime.isEnabled) {
      await _runtime.refreshAvailableTargets();
      if (mounted) setState(() => _discovering = false);
      return;
    }
    setState(() {
      _discovering = true;
      _error = null;
    });
    try {
      await _runtime.discoverTrustedTargets();
    } catch (error) {
      if (mounted) setState(() => _error = 'Discovery failed: $error');
    } finally {
      if (mounted) setState(() => _discovering = false);
    }
  }

  Future<void> _enableConnect() async {
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await _runtime.start();
      await _startLiveDiscovery();
    } catch (error) {
      if (mounted) setState(() => _error = 'Could not enable Connect: $error');
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  void _showPill(String message) => ConnectPill.show(message);

  Future<void> _chooseLocal() async {
    setState(() => _connecting = true);
    try {
      await _runtime.selectLocal();
      _showPill('Playback switched to this device.');
      _close();
    } catch (error) {
      if (mounted) {
        setState(() => _error = 'Could not switch to this device: $error');
      }
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _chooseTarget(
    ConnectDeviceTarget target,
    ConnectDirection direction,
  ) async {
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      await _runtime.connect(target, direction);
      _showPill(connectModeMessage(direction, target.device));
      _close();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _toggleZone(ConnectDeviceTarget target, bool on) async {
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      if (on) {
        await _runtime.addToZone(target);
        _showPill(
          connectModeMessage(ConnectDirection.bothWays, target.device),
        );
      } else {
        await _runtime.removeFromZone(target.device.deviceId);
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  /// Closes this sheet, unless it is already closing: a second pop would
  /// take the home screen with it and leave a black one.
  void _close() {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    Navigator.of(context, rootNavigator: true).pop();
  }

  void _openSettings() {
    _close();
    ref
        .read(appNavigationProvider.notifier)
        .showSettingsCategory(id: 'connect', title: 'Looper Connect');
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _runtime,
      builder: (context, _) {
        final remote = _runtime.isControllingRemote;
        final targets = _runtime.availableTargets;
        final linked = targets.where((t) => t.isConnected).toList();
        final zone = _runtime.zoneMembers;
        return AppBottomSheetContainer(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.s16,
            AppSpacing.s16,
            AppSpacing.s16,
            AppSpacing.s12,
          ),
          child: Theme(
            data: settingsTheme(Theme.of(context)),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.75,
              ),
              child: SingleChildScrollView(
                child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const SizedBox(width: 38),
                    Expanded(
                      child: Text(
                        'Playback device',
                        textAlign: TextAlign.center,
                        style: AppFonts.jostStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    ConnectIconButton(
                      icon: LucideIcons.refreshCw,
                      tooltip: 'Search again',
                      onPressed: _discovering || _connecting ? null : _discover,
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.s16),
                SettingsCardBox(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _DeviceRow(
                        icon: connectPlatformIcon(Platform.operatingSystem),
                        title: 'This device',
                        subtitle: remote
                            ? 'Switch playback back here'
                            : _runtime.hasActiveSession
                            ? 'Stop sharing and play only here'
                            : 'Playing here',
                        selected: !remote,
                        onTap: _connecting ? null : _chooseLocal,
                      ),
                      for (final target in targets) ...[
                        const Divider(
                          height: 1,
                          indent: 20,
                          endIndent: 20,
                          color: kSettingsSubDivider,
                        ),
                        _DeviceRow(
                          icon: connectPlatformIcon(target.device.platform),
                          deviceId: target.device.deviceId,
                          title: connectPeerTitle(
                            target.device.deviceId,
                            target.device.deviceName,
                          ),
                          subtitle: _targetSubtitle(target, _runtime),
                          selected:
                              _runtime.directionFor(target.device.deviceId) !=
                              null,
                          offline: !target.isAvailable,
                          online: target.isConnected,
                          onTap: null,
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(
                            AppSpacing.s16,
                            0,
                            AppSpacing.s16,
                            AppSpacing.s12,
                          ),
                          child: ConnectDirectionButtons(
                            enabled: target.isAvailable && !_connecting,
                            current: _runtime.directionFor(
                              target.device.deviceId,
                            ),
                            onChoose: (direction) =>
                                _chooseTarget(target, direction),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (linked.length > 1) ...[
                  const SizedBox(height: AppSpacing.s12),
                  SettingsCardBox(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ListTile(
                          title: Text(context.l10n.connectZoneTitle),
                          subtitle: Text(context.l10n.connectZoneHint),
                        ),
                        for (final target in linked)
                          SettingsSwitchTile(
                            title: Text(
                              connectPeerTitle(
                                target.device.deviceId,
                                target.device.deviceName,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            value: zone.contains(target.device.deviceId),
                            onChanged: _connecting
                                ? null
                                : (on) => _toggleZone(target, on),
                          ),
                      ],
                    ),
                  ),
                ],
                if (_discovering || _connecting) ...[
                  const SizedBox(height: AppSpacing.s12),
                  const ConnectProgressBar(),
                ],
                if (!_runtime.isEnabled) ...[
                  const SizedBox(height: AppSpacing.s10),
                  ConnectNotice(
                    text: 'Looper Connect is off. Turn it on to see devices.',
                    action: ConnectButton(
                      label: 'Turn on',
                      height: 34,
                      onPressed: _connecting ? null : _enableConnect,
                    ),
                  ),
                ] else if (targets.isEmpty && !_discovering) ...[
                  const SizedBox(height: AppSpacing.s10),
                  ConnectNotice(
                    text:
                        'No paired devices found on this Wi-Fi. Pair one, or '
                        'invite someone far away, in Looper Connect settings.',
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: AppSpacing.s10),
                  ConnectNotice(text: _error!, error: true),
                ],
                const SizedBox(height: AppSpacing.s12),
                ConnectButton(
                  label: 'Looper Connect settings',
                  icon: LucideIcons.settings,
                  primary: false,
                  height: 46,
                  onPressed: _connecting ? null : _openSettings,
                ),
              ],
            ),
              ),
            ),
          ),
        );
      },
    );
  }
}

String _targetSubtitle(ConnectDeviceTarget target, ConnectRuntime runtime) {
  final device = target.device;
  final dir = runtime.directionFor(device.deviceId);
  return [
    if (target.isConnected) connectLinkType(target),
    if (connectPeerTitle(device.deviceId, device.deviceName) !=
        device.deviceName)
      device.deviceName,
    if (dir != null)
      _directionLabel(dir)
    else if (target.isConnected)
      'Pick a sync mode'
    else if (target.peer != null)
      'Nearby · pick a sync mode'
    else
      'Not on this Wi-Fi',
  ].join(' · ');
}

String _directionLabel(ConnectDirection? direction) => switch (direction) {
  ConnectDirection.bothWays => 'Both · listening together',
  ConnectDirection.toThere => 'Forward · playing there',
  ConnectDirection.toHere => 'Current · playing here',
  null => '',
};

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.offline = false,
    this.online = false,
    this.deviceId,
  });

  final IconData icon;
  final String? deviceId;
  final String title;
  final String subtitle;
  final bool selected;
  final bool offline;

  /// Linked right now, not merely seen nearby.
  final bool online;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Opacity(
    opacity: offline ? 0.45 : 1,
    child: ListTile(
      onTap: onTap,
      leading: deviceId == null
          ? ConnectDeviceBadge(icon: icon, active: selected)
          : ConnectOnlineDot(
              online: online,
              child: ConnectPeerAvatar(
                deviceId: deviceId!,
                fallbackIcon: icon,
                active: selected,
              ),
            ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: offline
          ? const Icon(LucideIcons.wifiOff, size: 18, color: Colors.white)
          : selected
          ? const Icon(LucideIcons.check, size: 20, color: Colors.white)
          : null,
    ),
  );
}
