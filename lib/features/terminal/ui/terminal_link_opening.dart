import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:xterm2/xterm.dart' show CellOffset;

import '../../../shared/dialogs/app_dialogs.dart';
import '../terminal_links.dart';
import '../terminal_session.dart';

/// Opens [url] in the browser, if it is a web address.
Future<void> openTerminalUrl(BuildContext context, String url) async {
  final uri = TerminalLinks.openable(url);
  var opened = false;
  try {
    opened = uri != null && await launchUrl(uri, mode: LaunchMode.externalApplication);
  } on Object {
    // No browser, or none that takes it.
  }
  if (!opened && context.mounted) showError(context, 'Could not open $url');
}

/// Opens a link a program put behind other text (OSC 8). The text may say
/// anything, so the real address is shown first, and only web pages open.
Future<void> openTerminalHyperlink(BuildContext context, String target) async {
  final uri = TerminalLinks.openable(target);
  if (uri == null) {
    showInfo(context, 'Only http and https links can be opened from a terminal.');
    return;
  }
  final ok = await confirmDialog(
    context,
    title: 'Open this link?',
    message: 'The text in the terminal leads to ${uri.host}:\n\n$target',
    confirmLabel: 'Open',
  );
  if (ok && context.mounted) await openTerminalUrl(context, target);
}

/// The link at [cell]: what to show about it and how to open it.
({String address, bool hidden})? terminalLinkAt(TerminalSession session, CellOffset cell) {
  final hidden = session.terminal.hyperlinkAt(cell);
  if (hidden != null) {
    return TerminalLinks.openable(hidden) == null ? null : (address: hidden, hidden: true);
  }
  final shown = TerminalLinks.at(session.terminal, cell);
  return shown == null || TerminalLinks.openable(shown) == null ? null : (address: shown, hidden: false);
}
