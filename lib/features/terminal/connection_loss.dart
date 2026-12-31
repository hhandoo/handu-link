import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'terminal_session.dart';
import 'workspace_controller.dart';

/// Watches the open terminals for connections lost where the user is not
/// looking: in another tab, or while another page covers the terminals.
///
/// The state holds the sessions whose loss was not seen yet, for the mark
/// on their tabs. A session leaves it when it is looked at, connects again
/// or is closed.
class ConnectionLoss extends Notifier<Set<String>> {
  final _watched = <TerminalSession, TerminalStatus>{};
  final _listeners = <TerminalSession, void Function()>{};
  bool _terminalsShown = false;

  /// Told about each loss as it happens. Set by the app shell.
  void Function(TerminalSession session)? onLost;

  @override
  Set<String> build() {
    ref.listen(workspaceProvider, (_, _) => _follow(), fireImmediately: true);
    ref.onDispose(() {
      _listeners.forEach((s, l) => s.removeListener(l));
      _listeners.clear();
      _watched.clear();
    });
    return const {};
  }

  /// Whether the terminals page is the one shown.
  set terminalsShown(bool shown) {
    if (_terminalsShown == shown) return;
    _terminalsShown = shown;
    _seen();
  }

  bool _isShown(TerminalSession s) =>
      _terminalsShown && (ref.read(workspaceProvider).activeTab?.leaves.any((leaf) => leaf.sessionId == s.id) ?? false);

  void _follow() {
    final sessions = ref.read(workspaceProvider.notifier).sessions.toSet();
    for (final s in _listeners.keys.toSet().difference(sessions)) {
      s.removeListener(_listeners.remove(s)!);
      _watched.remove(s);
    }
    for (final s in sessions.difference(_listeners.keys.toSet())) {
      void listener() => _onSession(s);
      _listeners[s] = listener;
      _watched[s] = s.status;
      s.addListener(listener);
    }
    _seen();
  }

  void _onSession(TerminalSession s) {
    final before = _watched[s];
    if (before == s.status) return;
    _watched[s] = s.status;
    if (s.status == TerminalStatus.connected && state.contains(s.id)) state = {...state}..remove(s.id);
    // From connected only: a retry that fails again is the same loss.
    if (s.status != TerminalStatus.disconnected || before != TerminalStatus.connected || _isShown(s)) return;
    state = {...state, s.id};
    onLost?.call(s);
  }

  void _seen() {
    if (stateOrNull?.isEmpty ?? true) return;
    final open = {for (final s in _listeners.keys) s.id: s};
    final left = state.where((id) => open[id] != null && !_isShown(open[id]!)).toSet();
    if (left.length != state.length) state = left;
  }
}

final connectionLossProvider = NotifierProvider<ConnectionLoss, Set<String>>(ConnectionLoss.new);
