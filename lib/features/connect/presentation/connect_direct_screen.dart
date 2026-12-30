import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/features/settings/presentation/widgets/settings_widgets.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:share_plus/share_plus.dart';

import '../connect_direct_codes.dart';
import '../connect_direct_host.dart';
import '../connect_direct_link.dart';
import '../connect_discovery_service.dart';
import '../connect_link.dart';
import '../connect_routes.dart';
import '../connect_runtime.dart';
import 'connect_device_picker.dart';
import 'connect_invite_check_sheet.dart';
import 'connect_scan_screen.dart';
import 'connect_ui.dart';

/// Links two phones over the internet without a server: send an invite, or
/// paste an invite or reply that arrived in a chat.
class ConnectDirectScreen extends StatefulWidget {
  const ConnectDirectScreen({super.key, this.code});

  /// An invite or reply that opened this screen.
  final String? code;

  @override
  State<ConnectDirectScreen> createState() => _ConnectDirectScreenState();
}

enum _Step { start, invited, joining, reply, linking, linked }

class _ConnectDirectScreenState extends State<ConnectDirectScreen> {
  final _runtime = ConnectRuntime.instance;
  late final AppLifecycleListener _lifecycle;
  _Step _step = _Step.start;
  bool _busy = false;
  String? _error;
  String _peerName = '';
  String? _invite;

  /// The link to send first; null when only [_invite] itself can work.
  String? _shortInvite;
  ConnectDirectJoin? _join;

  /// This phone's addresses, and both phones' once a code was read.
  ConnectAddresses? _mine;
  ({ConnectAddresses mine, ConnectAddresses theirs})? _routes;

  Future<void> _checkNetwork() async {
    try {
      final mine = await ConnectAddresses.ofThisPhone();
      LoggerHelper.record('Connect network check: $mine');
      if (mounted) setState(() => _mine = mine);
    } catch (error) {
      LoggerHelper.write('Connect network check failed', error);
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_checkNetwork());
    // Coming back from the settings after switching networks.
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(_checkNetwork()),
    );
    final code = widget.code;
    if (code != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _useCode(code));
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    // A sent invite stays active in the background; a half-done join doesn't.
    final join = _join;
    if (join != null && _step != _Step.linked) {
      unawaited(_runtime.direct.cancelJoin(join.sid));
    }
    super.dispose();
  }

  void _fail(Object error) {
    LoggerHelper.write('Connect internet link failed at ${_step.name}', error);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _step = _invite != null && _runtime.direct.hasPendingInvite
          ? _Step.invited
          : _Step.start;
      _error = error.toString().replaceFirst('Bad state: ', '');
    });
  }

  Future<void> _share(String Function(String link) text, String link) async =>
      SharePlus.instance.share(
        ShareParams(text: text(await shareableLink(link))),
      );

  String _inviteText(String link) =>
      'Listen together with me on Looper Music. Tap the link, or copy this '
      'message and tap Paste code in Looper (Account > Looper Connect > '
      'Connect over the internet).\n\n$link';

  String _replyText(String link) =>
      'My Looper reply. Tap the link, or copy this message and tap Paste code '
      'in Looper.\n\n$link';

  Future<void> _shareInvite(String link) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final selected = await showConnectInviteCheckSheet(
        context,
        link: link,
        longLink: link == _shortInvite ? _invite : null,
      );
      if (mounted && selected != null) await _share(_inviteText, selected);
    } catch (error) {
      _fail(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _createInvite() async {
    setState(() {
      _busy = true;
      _error = null;
      _routes = null;
    });
    try {
      final link = await _runtime.createInternetInvite();
      final short = ConnectShortInvite.of(
        ConnectDirectInvite.tryParse(link)!,
      )?.toLink();
      if (!mounted) return;
      setState(() {
        _invite = link;
        _shortInvite = short;
        _busy = false;
        _step = _Step.invited;
      });
      await _shareInvite(short ?? link);
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    if (mounted) await _useCode(text);
  }

  Future<void> _useCode(String text) async {
    if (_busy) return;
    final reply = ConnectDirectReply.tryParse(text);
    final short = ConnectShortInvite.tryParse(text);
    LoggerHelper.record(
      'Connect code read: ${reply != null
          ? 'reply'
          : short != null
          ? 'short invite'
          : ConnectDirectInvite.tryParse(text) != null
          ? 'invite'
          : hasDirectCode(text)
          ? 'damaged or another version'
          : 'none'}, ${text.length} letters',
    );
    if (reply != null) return _acceptReply(reply);
    if (short != null) return _joinShort(short);
    final invite = ConnectDirectInvite.tryParse(text);
    if (invite != null) {
      return _joinInvite(invite, ConnectInvite.localPart(text, invite));
    }
    setState(
      () => _error = hasDirectCode(text)
          ? 'This code is damaged or from another Looper version. Update '
                'Looper on both phones, then send a new invite.'
          : 'No Looper code found. Copy the whole message from the chat, then '
                'tap Paste code.',
    );
  }

  Future<void> _acceptReply(ConnectDirectReply reply) async {
    setState(() {
      _busy = true;
      _error = null;
      _routes = null;
      _peerName = reply.name;
    });
    try {
      final accepted = await _runtime.acceptInternetReply(reply);
      if (mounted) {
        setState(() {
          _step = _Step.linking;
          _routes = _runtime.rtc.routesOf(reply.sid);
        });
      }
      await accepted.opened;
      _linked();
    } catch (error) {
      _fail(error);
    }
  }

  /// Pairs over Wi-Fi when the QR's device is on this network.
  Future<bool> _pairLocally(ConnectInvite local) async {
    try {
      if (!_runtime.isEnabled) await _runtime.start();
      await _runtime.pairing
          .pairWithPeer(peer: local.peer, pin: local.pin)
          .timeout(const Duration(seconds: 6));
      await _runtime.rememberDevice(local.deviceId);
      return true;
    } on ConnectLocalNetworkDenied {
      rethrow;
    } catch (error) {
      LoggerHelper.write('Connect QR: not on this Wi-Fi', error);
      return false;
    }
  }

  Future<void> _joinShort(ConnectShortInvite short) async {
    final l10n = context.l10n;
    setState(() {
      _busy = true;
      _error = null;
      _routes = null;
      _peerName = '';
      _step = _Step.joining;
    });
    try {
      if (!_runtime.isEnabled) await _runtime.start();
      final (:invite, :answered) = await fetchShortInvite(short);
      LoggerHelper.record(
        'Connect short invite: ${invite != null
            ? 'fetched'
            : answered
            ? 'used or expired'
            : 'the other phone cannot be reached'}',
      );
      if (!mounted) return;
      if (invite == null) {
        throw StateError(
          answered ? l10n.connectShortUsed : l10n.connectShortUnreachable,
        );
      }
      await _joinInvite(invite, null);
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> _joinInvite(
    ConnectDirectInvite invite,
    ConnectInvite? local,
  ) async {
    setState(() {
      _busy = true;
      _error = null;
      _routes = null;
      _peerName = invite.name;
      _step = _Step.joining;
    });
    try {
      final previous = _join;
      if (previous != null) await _runtime.direct.cancelJoin(previous.sid);
      if (local != null && await _pairLocally(local)) return _linked();
      if (!mounted) return;
      final join = await _runtime.joinInternetInvite(invite);
      if (!mounted) {
        await _runtime.direct.cancelJoin(join.sid);
        return;
      }
      _join = join;
      _routes = _runtime.rtc.routesOf(join.sid);
      unawaited(
        join.delivered.then((delivered) {
          if (!mounted || _step != _Step.joining || _join != join) return;
          setState(() => _step = delivered ? _Step.linking : _Step.reply);
        }),
      );
      await join.opened;
      _linked();
    } catch (error) {
      _fail(error);
    }
  }

  void _linked() {
    HapticFeedback.mediumImpact();
    unawaited(_runtime.notifyTrustedDevicesChanged());
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = null;
      _step = _Step.linked;
    });
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: settingsTheme(Theme.of(context)),
    child: Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _runtime,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s20,
              AppSpacing.s12,
              AppSpacing.s20,
              AppSpacing.s32,
            ),
            children: [
              SettingsHeader(
                title: 'Over the internet',
                onBack: () => Navigator.of(context).maybePop(),
              ),
              const SizedBox(height: AppSpacing.s20),
              ..._body(),
              // What people report as broken.
              if (_step != _Step.linked) ...[
                const SizedBox(height: AppSpacing.s16),
                ConnectNotice(text: context.l10n.connectGoodToKnow),
              ],
              if (_step != _Step.linked) ..._network(),
              if (_error != null) ...[
                const SizedBox(height: AppSpacing.s16),
                ConnectNotice(text: _error!, error: true),
              ],
            ],
          ),
        ),
      ),
    ),
  );

  Widget _card(String title, String text) => SettingsCardBox(
    padding: const EdgeInsets.all(AppSpacing.s20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: kSettingsRowTitle),
        const SizedBox(height: AppSpacing.s6),
        Text(text, style: kSettingsRowSubtitle),
      ],
    ),
  );

  /// What this phone's network offers, and what is wrong when the two phones
  /// have no address in common.
  List<Widget> _network() {
    final mine = _routes?.mine ?? _mine;
    final theirs = _routes?.theirs;
    if (mine == null) return const [];
    final l10n = context.l10n;
    String state(ConnectAddresses a) => [
      'IPv6: ${a.ipv6.isEmpty ? l10n.connectNetNone : l10n.connectNetReady}',
      'IPv4: ${a.publicIPv4.isNotEmpty
          ? l10n.connectNetReady
          : a.sharedIPv4.isNotEmpty
          ? l10n.connectNetShared
          : l10n.connectNetNone}',
    ].join('\n');
    final problem = !mine.hasIPv4 && mine.ipv6.isEmpty
        ? l10n.connectNetOffline
        : theirs != null && !mine.canReach(theirs)
        ? (mine.ipv6.isEmpty
              ? l10n.connectNetNoIpv6Here
              : l10n.connectNetNoIpv6There(_peerName))
        : theirs == null && mine.ipv6.isEmpty && mine.publicIPv4.isEmpty
        ? l10n.connectNetNoIpv6Here
        : null;
    return [
      _gap,
      _card(l10n.connectNetThisPhone, state(mine)),
      if (theirs != null) ...[_gap, _card(_peerName, state(theirs))],
      if (problem != null) ...[_gap, ConnectNotice(text: problem, error: true)],
    ];
  }

  static const _gap = SizedBox(height: AppSpacing.s12);

  Widget get _scanButton => ConnectButton(
    label: context.l10n.connectScanQr,
    icon: LucideIcons.scanLine,
    primary: false,
    onPressed: _busy ? null : _scan,
  );

  Future<void> _scan() async {
    final code = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const ConnectScanScreen()),
    );
    if (code != null && mounted) await _useCode(code);
  }

  Widget get _pasteButton => ConnectButton(
    label: 'Paste code',
    icon: LucideIcons.clipboardPaste,
    primary: _step == _Step.invited,
    onPressed: _busy ? null : _paste,
  );

  List<Widget> _body() => switch (_step) {
    _Step.start => [
      _card(
        'Phone to phone, no server',
        'Send an invite in any chat, or paste one you got. The link is '
            'encrypted. Codes include this phone\'s network address, so send '
            'them only to the person you want to connect with.',
      ),
      _gap,
      ConnectButton(
        label: _busy ? 'Making invite…' : 'Send an invite',
        icon: LucideIcons.send,
        busy: _busy,
        onPressed: _createInvite,
      ),
      _gap,
      _pasteButton,
      if (connectQrScanSupported) ...[_gap, _scanButton],
    ],
    _Step.invited => [
      _card(
        'Invite ready',
        'It works once, for 30 minutes, while Looper stays open. Play music '
            'to keep Looper awake while you chat.\n\nIf the other phone can '
            'reach yours, they link by themselves. If you get a reply code '
            'back, copy that message and paste it here.',
      ),
      _gap,
      _pasteButton,
      if (connectQrScanSupported) ...[_gap, _scanButton],
      _gap,
      ConnectButton(
        label: 'Share invite again',
        icon: LucideIcons.send,
        primary: false,
        onPressed: _busy ? null : () => _shareInvite(_shortInvite ?? _invite!),
      ),
      if (_shortInvite != null) ...[
        _gap,
        _card(context.l10n.connectLongLink, context.l10n.connectLongLinkHint),
        _gap,
        ConnectButton(
          label: context.l10n.connectLongLink,
          icon: LucideIcons.link,
          primary: false,
          onPressed: _busy ? null : () => _shareInvite(_invite!),
        ),
      ],
      if (_runtime.availableTargets.any((t) => t.isInternet)) ...[
        _gap,
        ConnectNotice(
          text: 'A phone is linked over the internet.',
          success: true,
          action: ConnectButton(
            label: 'Choose',
            height: 34,
            onPressed: () => showConnectDevicePicker(context),
          ),
        ),
      ],
    ],
    _Step.joining => [
      _card(
        'Contacting ${_peerName.isEmpty ? 'the other phone' : _peerName}…',
        'Trying to reach that phone directly.',
      ),
      _gap,
      const ConnectProgressBar(),
    ],
    _Step.reply => [
      _card(
        'Send this reply to $_peerName',
        'Their network blocks incoming links, so they need your reply code. '
            'Send it, then come back and keep this screen open until you are '
            'linked.',
      ),
      _gap,
      ConnectButton(
        label: 'Send reply',
        icon: LucideIcons.send,
        onPressed: () => _share(_replyText, _join!.replyLink),
      ),
      _gap,
      SettingsCardBox(
        padding: const EdgeInsets.all(AppSpacing.s20),
        child: Column(
          children: [
            Text(
              context.l10n.connectReplyQr,
              textAlign: TextAlign.center,
              style: kSettingsRowSubtitle,
            ),
            const SizedBox(height: AppSpacing.s16),
            ConnectQr(data: _join!.replyLink),
          ],
        ),
      ),
      _gap,
      const ConnectProgressBar(),
    ],
    _Step.linking => [
      _card(
        'Linking with $_peerName…',
        'Keep Looper open on both phones. This can take a few minutes.',
      ),
      _gap,
      const ConnectProgressBar(),
    ],
    _Step.linked => [
      ConnectNotice(text: 'Linked with $_peerName.', success: true),
      _gap,
      ConnectButton(
        label: 'Choose how to listen',
        icon: LucideIcons.headphones,
        onPressed: () => showConnectDevicePicker(context),
      ),
      _gap,
      ConnectButton(
        label: 'Done',
        primary: false,
        onPressed: () => Navigator.of(context).maybePop(),
      ),
    ],
  };
}
