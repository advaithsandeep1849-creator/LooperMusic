import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/online/data/open_subsonic_client.dart';
import 'package:looper_player/features/online/data/server_credentials_store.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

/// Configuration screen for OpenSubsonic / Navidrome lossless audio servers.
class OpenSubsonicSettingsScreen extends StatefulWidget {
  const OpenSubsonicSettingsScreen({super.key});

  @override
  State<OpenSubsonicSettingsScreen> createState() =>
      _OpenSubsonicSettingsScreenState();
}

class _OpenSubsonicSettingsScreenState
    extends State<OpenSubsonicSettingsScreen> {
  final _nameCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _userCtrl = TextEditingController();
  final _passCtrl = TextEditingController();

  bool _allowInsecureHttp = false;
  bool _obscurePassword = true;
  bool _busy = false;
  String? _statusMessage;
  bool _statusIsError = false;

  List<OpenSubsonicServerConfig> _servers = const [];
  String? _activeServerId;

  @override
  void initState() {
    super.initState();
    _loadServers();
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadServers() async {
    final state = await ServerCredentialsStore.instance.loadState();
    if (!mounted) return;
    setState(() {
      _servers = state.servers;
      _activeServerId = state.activeServerId;
    });
  }

  Future<void> _testConnection() async {
    await _runConnectionCheck(saveOnSuccess: false);
  }

  Future<void> _saveServer() async {
    await _runConnectionCheck(saveOnSuccess: true);
  }

  Future<void> _runConnectionCheck({required bool saveOnSuccess}) async {
    setState(() {
      _busy = true;
      _statusMessage = null;
      _statusIsError = false;
    });

    try {
      final normalizedUrl = ServerCredentialsStore.validateAndNormalizeUrl(
        _urlCtrl.text,
        allowInsecureHttp: _allowInsecureHttp,
      );
      final username = _userCtrl.text.trim();
      final password = _passCtrl.text;
      if (username.isEmpty || password.isEmpty) {
        throw const ServerUrlValidationException(
          'Username and password are required',
        );
      }

      final serverId = ServerCredentialsStore.buildServerId(
        normalizedUrl,
        username,
      );
      final displayName = _nameCtrl.text.trim().isNotEmpty
          ? _nameCtrl.text.trim()
          : Uri.parse(normalizedUrl).host;

      var config = OpenSubsonicServerConfig(
        serverId: serverId,
        displayName: displayName,
        baseUrl: normalizedUrl,
        allowInsecureHttp: _allowInsecureHttp,
      );
      final creds = OpenSubsonicCredentials(
        username: username,
        password: password,
      );

      final client = OpenSubsonicClient(config: config, credentials: creds);
      final OpenSubsonicServerInfo info;
      try {
        info = await client.ping();
      } finally {
        client.close();
      }

      config = config.copyWith(
        serverType: info.serverType,
        apiVersion: info.apiVersion,
        isOpenSubsonic: info.openSubsonic,
      );

      if (saveOnSuccess) {
        await ServerCredentialsStore.instance.saveServer(config, creds);
        await _loadServers();
      }

      if (!mounted) return;
      final serverLabel = info.serverType ?? 'Subsonic server';
      final versionLabel = info.serverVersion ?? info.apiVersion;
      setState(() {
        _statusIsError = false;
        _statusMessage = saveOnSuccess
            ? 'Saved $serverLabel ($versionLabel)'
            : 'Connected to $serverLabel ($versionLabel)';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusIsError = true;
        _statusMessage = e.toString();
      });
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(
          'OpenSubsonic / Navidrome',
          style: AppFonts.settingsStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            'Connect your own OpenSubsonic-compatible music server (such as Navidrome) to download original FLAC tracks you are authorized to access.',
            style: AppFonts.settingsStyle(color: Colors.white70, fontSize: 13),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _nameCtrl,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              labelText: 'Server Name (optional)',
              hintText: 'Home Navidrome',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _urlCtrl,
            keyboardType: TextInputType.url,
            autocorrect: false,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              labelText: 'Server URL',
              hintText: 'https://music.example.com',
            ),
          ),
          const SizedBox(height: 8),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            value: _allowInsecureHttp,
            onChanged: (v) => setState(() => _allowInsecureHttp = v),
            title: Text(
              'Allow insecure HTTP (LAN only)',
              style: AppFonts.settingsStyle(color: Colors.white, fontSize: 14),
            ),
            subtitle: Text(
              'HTTPS is required by default. Enabling HTTP sends credentials and audio unencrypted; use only on trusted local networks.',
              style: AppFonts.settingsStyle(
                color: _allowInsecureHttp ? Colors.amberAccent : Colors.white54,
                fontSize: 12,
              ),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _userCtrl,
            autocorrect: false,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'Username'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _passCtrl,
            obscureText: _obscurePassword,
            autocorrect: false,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              labelText: 'Password',
              suffixIcon: IconButton(
                icon: Icon(
                  _obscurePassword ? LucideIcons.eye : LucideIcons.eyeOff,
                  color: Colors.white54,
                ),
                onPressed: () =>
                    setState(() => _obscurePassword = !_obscurePassword),
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (_statusMessage != null) ...[
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: (_statusIsError ? Colors.redAccent : Colors.greenAccent)
                    .withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: _statusIsError ? Colors.redAccent : Colors.greenAccent,
                ),
              ),
              child: Text(
                _statusMessage!,
                style: AppFonts.settingsStyle(
                  color: _statusIsError ? Colors.redAccent : Colors.greenAccent,
                  fontSize: 13,
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _busy ? null : _testConnection,
                  child: const Text('Test Connection'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  style: FilledButton.styleFrom(backgroundColor: accent),
                  onPressed: _busy ? null : _saveServer,
                  child: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Save Server'),
                ),
              ),
            ],
          ),
          if (_servers.isNotEmpty) ...[
            const SizedBox(height: 24),
            Text(
              'Configured Servers',
              style: AppFonts.settingsStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            for (final s in _servers)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  s.serverId == _activeServerId
                      ? LucideIcons.circleCheck
                      : LucideIcons.server,
                  color: s.serverId == _activeServerId
                      ? accent
                      : Colors.white54,
                ),
                title: Text(
                  s.displayName,
                  style: AppFonts.settingsStyle(color: Colors.white),
                ),
                subtitle: Text(
                  '${s.baseUrl}${s.serverType != null ? ' • ${s.serverType}' : ''}',
                  style: AppFonts.settingsStyle(
                    color: Colors.white54,
                    fontSize: 12,
                  ),
                ),
                onTap: () async {
                  await ServerCredentialsStore.instance.setActiveServer(
                    s.serverId,
                  );
                  await _loadServers();
                },
                trailing: IconButton(
                  icon: const Icon(LucideIcons.trash2, color: Colors.white54),
                  onPressed: () async {
                    await ServerCredentialsStore.instance.deleteServer(
                      s.serverId,
                    );
                    await _loadServers();
                  },
                ),
              ),
          ],
        ],
      ),
    );
  }
}
