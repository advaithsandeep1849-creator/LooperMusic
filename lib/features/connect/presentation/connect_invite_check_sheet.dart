import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/core/utils/logger_helper.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';

import '../connect_direct_host.dart';
import '../connect_routes.dart';
import 'connect_pair_sheet.dart';
import 'connect_ui.dart';

/// Tests this phone's network before an invite is shared. Returns the link to
/// share, or null when dismissed. [longLink] is set when [link] is the short
/// one.
Future<String?> showConnectInviteCheckSheet(
  BuildContext context, {
  required String link,
  String? longLink,
}) => showModalBottomSheet<String>(
  context: context,
  useRootNavigator: true,
  isScrollControlled: true,
  backgroundColor: Colors.transparent,
  builder: (_) => _CheckSheet(link: link, longLink: longLink),
);

typedef _Result = ({ConnectAddresses? mine, bool ipv6});

class _CheckSheet extends StatefulWidget {
  const _CheckSheet({required this.link, this.longLink});

  final String link;
  final String? longLink;

  @override
  State<_CheckSheet> createState() => _CheckSheetState();
}

class _CheckSheetState extends State<_CheckSheet> {
  late final Future<_Result> _check = _run();

  static Future<_Result> _run() async {
    final reached = canReachInvitePageOverIPv6();
    ConnectAddresses? mine;
    try {
      mine = await ConnectAddresses.ofThisPhone();
    } catch (error) {
      LoggerHelper.write('Connect invite check failed', error);
    }
    final ipv6 = await reached;
    LoggerHelper.record('Connect invite check: $mine; IPv6 reached: $ipv6');
    return (mine: mine, ipv6: ipv6);
  }

  @override
  Widget build(BuildContext context) => AppBottomSheetContainer(
    child: Flexible(
      child: SingleChildScrollView(
        child: FutureBuilder<_Result>(
          future: _check,
          builder: (context, snapshot) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: _body(context, snapshot.data),
          ),
        ),
      ),
    ),
  );

  List<Widget> _body(BuildContext context, _Result? result) {
    final l10n = context.l10n;
    const gap = SizedBox(height: AppSpacing.s10);
    final longLink = widget.longLink;
    final mine = result?.mine;
    // Certain only one way: nothing on this phone can be called. Whether a
    // firewall lets a call in can only be seen from another phone.
    final blocked =
        mine != null && mine.ipv6.isEmpty && mine.publicIPv4.isEmpty;
    // The short link needs the other phone to call this one.
    final preferLong =
        longLink != null && result != null && (blocked || !result.ipv6);

    Widget share(String label, String value, {required bool primary}) =>
        ConnectButton(
          label: label,
          primary: primary,
          onPressed: result == null
              ? null
              : () => Navigator.pop(context, value),
        );

    return [
      ConnectSheetTitle(
        title: l10n.connectCheckTitle,
        subtitle: result == null
            ? l10n.connectCheckRunning
            : l10n.connectCheckKeepOpen,
      ),
      const SizedBox(height: AppSpacing.s20),
      if (result == null)
        const ConnectProgressBar()
      else ...[
        ConnectNotice(
          text: result.ipv6
              ? l10n.connectCheckIpv6Ok
              : mine != null && mine.ipv6.isNotEmpty
              ? l10n.connectCheckIpv6Unreached
              : l10n.connectCheckIpv6None,
          success: result.ipv6,
          error: !result.ipv6,
        ),
        gap,
        ConnectNotice(
          text: blocked
              ? l10n.connectCheckIncomingBlocked
              : l10n.connectCheckIncomingUnknown,
          error: blocked,
        ),
        gap,
        ConnectNotice(
          text: longLink != null
              ? l10n.connectCheckShortHint
              : l10n.connectCheckReplyHint,
        ),
      ],
      const SizedBox(height: AppSpacing.s20),
      share(l10n.share, widget.link, primary: !preferLong),
      if (longLink != null) ...[
        gap,
        share(l10n.connectLongLink, longLink, primary: preferLong),
      ],
      gap,
      ConnectButton(
        label: l10n.cancel,
        primary: false,
        onPressed: () => Navigator.pop(context),
      ),
    ];
  }
}
