import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/ble/plaud_credentials.dart';
import 'sheet_action.dart';

/// Asks which of [recorders] to use, when more than one is paired. Shared by
/// "Record on Plaud" and the library header chip.
Future<PlaudDeviceCred?> pickPlaudRecorder(
    BuildContext context, List<PlaudDeviceCred> recorders) {
  final cred = context.read<PlaudCredentials>();
  final multi = cred.accounts.length > 1;
  return showModalBottomSheet<PlaudDeviceCred>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text('Which recorder?',
                  style: Theme.of(ctx).textTheme.titleLarge),
            ),
            for (final d in recorders)
              SheetAction(
                icon: Icons.settings_remote_outlined,
                title: d.name,
                subtitle: multi
                    ? 'Serial ${d.serial} · '
                        '${cred.accountFor(d.serial)?.fullLabel ?? ''}'
                    : 'Serial ${d.serial}',
                onTap: () => Navigator.pop(ctx, d),
              ),
          ],
        ),
      ),
    ),
  );
}
