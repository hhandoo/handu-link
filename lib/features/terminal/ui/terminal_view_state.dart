import 'package:flutter_riverpod/flutter_riverpod.dart';

/// View-only terminal state that should not live in the workspace model:
/// zoom offset, which panes show the find bar, and whether the terminals
/// fill the window.
class TerminalViewState2 {
  const TerminalViewState2({
    this.zoom = 0,
    this.findOpen = const {},
    this.findRequests = 0,
    this.findRequestedFor,
    this.fullScreen = false,
  });
  final double zoom;
  final Set<String> findOpen;

  /// Goes up each time Find is asked for in a pane that shows it already,
  /// and which pane that was.
  final int findRequests;
  final String? findRequestedFor;

  /// The terminals fill the window: no bars, no sidebar.
  final bool fullScreen;

  TerminalViewState2 _with({double? zoom, Set<String>? findOpen, String? findAgain, bool? fullScreen}) =>
      TerminalViewState2(
        zoom: zoom ?? this.zoom,
        findOpen: findOpen ?? this.findOpen,
        findRequests: findAgain == null ? findRequests : findRequests + 1,
        findRequestedFor: findAgain ?? findRequestedFor,
        fullScreen: fullScreen ?? this.fullScreen,
      );
}

class TerminalViewController extends Notifier<TerminalViewState2> {
  @override
  TerminalViewState2 build() => const TerminalViewState2();

  void zoom(double delta, {bool reset = false}) =>
      state = state._with(zoom: reset ? 0 : (state.zoom + delta).clamp(-8, 24));

  void toggleFind(String sessionId) {
    final open = {...state.findOpen};
    if (!open.remove(sessionId)) open.add(sessionId);
    state = state._with(findOpen: open);
  }

  /// Opens Find, or goes back to its field when it is open.
  void openFind(String sessionId) => state = state.findOpen.contains(sessionId)
      ? state._with(findAgain: sessionId)
      : state._with(findOpen: {...state.findOpen, sessionId});

  void closeFind(String sessionId) {
    if (!state.findOpen.contains(sessionId)) return;
    state = state._with(findOpen: {...state.findOpen}..remove(sessionId));
  }

  void setFullScreen(bool on) {
    if (state.fullScreen != on) state = state._with(fullScreen: on);
  }
}

final terminalViewStateProvider = NotifierProvider<TerminalViewController, TerminalViewState2>(
  TerminalViewController.new,
);
