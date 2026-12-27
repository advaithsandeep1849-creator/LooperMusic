import 'package:flutter/material.dart';
import 'package:looper_player/core/theme/app_tokens.dart';
import 'package:looper_player/core/utils/l10n.dart';
import 'package:looper_player/ui/widgets/sheets/app_bottom_sheet.dart';

import 'connect_pair_sheet.dart';
import 'connect_ui.dart';

/// Says that this phone's own IPv6 does not work, and what usually fixes it: a
/// new mobile data session.
Future<void> showConnectIpv6Sheet(
  BuildContext context, {
  required bool hasAddress,
}) => showModalBottomSheet<void>(
  context: context,
  useRootNavigator: true,
  isScrollControlled: true,
  backgroundColor: Colors.transparent,
  builder: (context) {
    final l10n = context.l10n;
    return AppBottomSheetContainer(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ConnectSheetTitle(
            title: l10n.connectIpv6SheetTitle,
            subtitle: l10n.connectIpv6AirplaneHint,
          ),
          const SizedBox(height: AppSpacing.s20),
          ConnectNotice(
            text: hasAddress
                ? l10n.connectCheckIpv6Unreached
                : l10n.connectCheckIpv6None,
            error: true,
          ),
          const SizedBox(height: AppSpacing.s20),
          ConnectButton(
            label: l10n.gotIt,
            onPressed: () => Navigator.pop(context),
          ),
        ],
      ),
    );
  },
);
