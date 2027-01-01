import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../lost_servers.dart';
import '../transfer_notices.dart';
import '../transfer_queue.dart';
import 'transfers_page.dart';

/// Tells about transfers on whatever page the user is.
class TransferToasts extends ConsumerStatefulWidget {
  const TransferToasts({super.key, required this.location, required this.child});
  final String location;
  final Widget child;

  @override
  ConsumerState<TransferToasts> createState() => _TransferToastsState();
}

class _TransferToastsState extends ConsumerState<TransferToasts> {
  TransferQueue? _queue;
  StreamSubscription<TransferEvent>? _events;
  late final _notices = TransferNotices(show: _show, isBusy: () => (_queue?.activeCount ?? 0) > 0);

  void _follow(TransferQueue queue) {
    if (identical(queue, _queue)) return;
    unawaited(_events?.cancel());
    _queue = queue;
    _events = queue.events.listen(_notices.add);
  }

  void _show(TransferNotice n) {
    if (!mounted) return;
    final onPage = widget.location == TransfersPage.path;
    if (n.tone != TransferNoticeTone.warning) {
      // The page shows it already.
      if (!onPage) showSuccess(context, n.message);
      return;
    }
    final address = n.lostServer;
    final terminals = address == null ? 0 : ref.read(lostServersProvider).tellOfTransfers(address);
    showWarning(
      context,
      n.message,
      hint: switch (terminals) {
        0 => n.hint,
        1 => '${n.hint} A terminal on it was disconnected too.',
        _ => '${n.hint} $terminals terminals on it were disconnected too.',
      },
      action: onPage
          ? null
          : (
              label: 'Show',
              onPressed: () {
                if (mounted) context.go(TransfersPage.path);
              },
            ),
    );
  }

  @override
  void dispose() {
    unawaited(_events?.cancel());
    _notices.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // The queue itself, not each of its reports.
    _follow(ref.watch(transferQueueProvider.select((q) => q)));
    return widget.child;
  }
}
