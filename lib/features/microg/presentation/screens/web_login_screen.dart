import 'dart:io';

import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_fonts.dart';
import 'package:looper_player/features/microg/domain/auth_session.dart';
import 'package:looper_player/features/microg/data/microg_platform.dart';
import 'package:looper_player/l10n/app_localizations.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'package:looper_player/core/theme/app_tokens.dart';

/// Engine B. Android shows Google's own sign-in page in a WebView and keeps
/// the music.youtube.com cookies once Google lands there. Desktop has no
/// WebView, so the user pastes the Cookie header of a music.youtube.com
/// request. With [startUrl] (a microG web sign-in link) Google signs the
/// WebView in without a password. Pops with an [AuthSession], or null.
class WebLoginScreen extends StatefulWidget {
  const WebLoginScreen({super.key, this.startUrl, this.microgAccount});

  final String? startUrl;

  /// The GmsCore account behind [startUrl], kept on the session.
  final String? microgAccount;

  @override
  State<WebLoginScreen> createState() => _WebLoginScreenState();
}

class _WebLoginScreenState extends State<WebLoginScreen> {
  static const _loginUrl =
      'https://accounts.google.com/ServiceLogin?service=youtube&passive=true'
      '&continue=https%3A%2F%2Fmusic.youtube.com%2F';
  static const _targetHost = 'music.youtube.com';

  WebViewController? _web;
  final _paste = TextEditingController();
  String? _pasteError;
  String? _webError;
  bool _done = false;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) _startWeb();
  }

  Future<void> _startWeb() async {
    if (mounted && _webError != null) {
      setState(() => _webError = null);
    }
    // Start from a clean cookie store so Google asks which account to use,
    // without letting an older WebView stall the screen indefinitely.
    try {
      await MicrogPlatform.clearWebCookies().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {}
    final web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(
        'Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: _check,
          onPageFinished: _check,
          onUrlChange: (change) {
            final url = change.url;
            if (url != null) _check(url);
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true && mounted && !_done) {
              setState(() => _webError = error.description);
            }
          },
        ),
      );
    await web.loadRequest(Uri.parse(widget.startUrl ?? _loginUrl));
    if (mounted) setState(() => _web = web);
  }

  Future<void> _check(String url) async {
    if (_done || _checking) return;
    final host = Uri.tryParse(url)?.host;
    if (host != _targetHost &&
        host != 'www.youtube.com' &&
        host != 'm.youtube.com') {
      return;
    }
    _checking = true;
    try {
      final header = await MicrogPlatform.webCookies('https://$_targetHost');
      final session = AuthSession.fromCookieHeader(
        header ?? '',
        microgAccount: widget.microgAccount,
      );
      if (session == null || _done || !mounted) return;
      _done = true;
      Navigator.of(context).pop(session);
    } finally {
      _checking = false;
    }
  }

  void _savePaste() {
    final session = AuthSession.fromCookieHeader(_paste.text);
    if (session == null) {
      setState(
        () => _pasteError = AppLocalizations.of(context)!.accountNoSapisid,
      );
      return;
    }
    Navigator.of(context).pop(session);
  }

  @override
  void dispose() {
    _paste.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final web = _web;
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      appBar: AppBar(
        title: Text(
          Platform.isAndroid ? l10n.accountSignInWeb : l10n.accountPasteCookies,
          style: AppFonts.jostStyle(
            color: Colors.white,
            fontWeight: FontWeight.w500,
          ),
        ),
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
      ),
      body: Platform.isAndroid
          ? _webError != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.s24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _webError!,
                            textAlign: TextAlign.center,
                            style: AppFonts.jostStyle(color: Colors.white70),
                          ),
                          const SizedBox(height: AppSpacing.s16),
                          FilledButton(
                            onPressed: _startWeb,
                            child: Text(l10n.retry),
                          ),
                        ],
                      ),
                    ),
                  )
                : web == null
                ? const Center(child: CircularProgressIndicator())
                : WebViewWidget(controller: web)
          : ListView(
              padding: const EdgeInsets.all(AppSpacing.s16),
              children: [
                Text(
                  l10n.accountPasteHelp,
                  style: AppFonts.jostStyle(color: Colors.white70),
                ),
                const SizedBox(height: AppSpacing.s16),
                TextField(
                  controller: _paste,
                  minLines: 4,
                  maxLines: 8,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: l10n.accountCookieHeader,
                    errorText: _pasteError,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: AppSpacing.s16),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    onPressed: _savePaste,
                    child: Text(l10n.save),
                  ),
                ),
              ],
            ),
    );
  }
}
