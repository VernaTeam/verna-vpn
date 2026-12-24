import 'package:flutter/material.dart';

import '../../../core/l10n/app_strings.dart';
import '../../../core/theme/palette.dart';
import '../../configs/data/config_actions.dart';
import '../data/channel_promo_store.dart';

/// The channel offer raised at launch when [ChannelPromoStore.due] says so.
///
/// Counted as shown the moment it opens, so a popup closed by the back button
/// or by leaving the app still waits its three days.
Future<void> showChannelPromoDialog(BuildContext context, S strings) async {
  final c = context.verna;
  await ChannelPromoStore.markShown();
  if (!context.mounted) return;
  final join = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: c.surface,
      icon: Icon(Icons.send_rounded, color: c.accent, size: 30),
      title: Text(
        strings.telegramChannel,
        textAlign: TextAlign.center,
        style: TextStyle(color: c.textPrimary, fontSize: 17),
      ),
      content: Text(
        strings.channelPromo,
        textAlign: TextAlign.center,
        style: TextStyle(color: c.textSecondary, fontSize: 13, height: 1.6),
      ),
      actionsAlignment: MainAxisAlignment.center,
      actions: [
        // Equal widths, so neither answer looks like the small print.
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(strings.notNow,
                    style: TextStyle(color: c.textSecondary)),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: c.accent,
                  foregroundColor: c.onAccent,
                ),
                onPressed: () => Navigator.pop(context, true),
                child: Text(strings.channelJoin),
              ),
            ),
          ],
        ),
      ],
    ),
  );
  if (join != true) return;
  await ChannelPromoStore.markJoined();
  await ConfigActions.openTelegram('Verna_VPN');
}
