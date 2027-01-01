import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:xterm2/xterm.dart' hide CursorStyle, TerminalThemes;

import '../../../app/theme/app_theme.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../terminal_session.dart';
import 'terminal_view_state.dart';

/// Scrolls [view] so that buffer line [line] shows, if it does not already.
void revealTerminalLine(TerminalViewState? view, int line, {bool center = true}) {
  final scroll = view?.scrollableState?.position;
  if (view == null || scroll == null || !scroll.hasContentDimensions) return;
  final height = view.renderTerminal.lineHeight;
  final top = line * height;
  final viewport = scroll.viewportDimension;
  if (top >= scroll.pixels && top + height <= scroll.pixels + viewport) return;
  final to = center ? top - viewport / 2 : (top < scroll.pixels ? top : top + height - viewport);
  scroll.jumpTo(to.clamp(scroll.minScrollExtent, scroll.maxScrollExtent));
}

/// Fixed width on a desktop, the remaining width on a phone.
class _FindFieldBox extends StatelessWidget {
  const _FindFieldBox({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Layout.isPhone(context) ? Expanded(child: child) : SizedBox(width: 260, child: child);
}

/// Find in the output of one terminal, above it.
class TerminalFindBar extends ConsumerStatefulWidget {
  const TerminalFindBar({super.key, required this.session, required this.viewKey, required this.onClose});
  final TerminalSession session;
  final GlobalKey<TerminalViewState> viewKey;
  final VoidCallback onClose;

  @override
  ConsumerState<TerminalFindBar> createState() => _TerminalFindBarState();
}

class _TerminalFindBarState extends ConsumerState<TerminalFindBar> {
  final _query = TextEditingController();
  final _field = FocusNode(debugLabel: 'find');
  bool _caseSensitive = false;
  bool _regex = false;
  bool _wholeWord = false;
  List<TerminalSearchMatch> _matches = const [];
  int _current = 0;
  String? _error;
  Timer? _pending;

  /// The matches highlighted: [_highlightFrom] up to [_highlightTo].
  int _highlightFrom = 0;
  int _highlightTo = 0;

  /// The current match, followed as output is added and old lines go.
  CellAnchor? _place;

  /// The output changed since the last search, so the matches may have moved.
  bool _stale = false;
  Timer? _refresh;

  /// Up to this many lines are searched at each key typed. A search reads
  /// every line, so a longer scrollback is searched once typing pauses.
  static const _searchAsYouType = 2000;

  /// Up to this many lines, the count also follows output as it arrives.
  static const _followOutput = 10000;

  /// More than any scrollback holds of a word someone looks for; past it the
  /// count says so. One letter in 200 000 full lines would be millions.
  static const _most = 200000;

  /// Highlighted at once, around the current match. Each costs two anchors
  /// that every later line of output has to carry along.
  static const _highlighted = 2000;

  Terminal get _terminal => widget.session.terminal;

  @override
  void initState() {
    super.initState();
    _terminal.addListener(_onOutput);
    _focusField();
  }

  /// After the frame: the terminal holds the focus until then, so the
  /// field's autofocus would not take it.
  void _focusField() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted) return;
    _field.requestFocus();
    _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
  });

  @override
  void dispose() {
    _pending?.cancel();
    _refresh?.cancel();
    _terminal.removeListener(_onOutput);
    _place?.dispose();
    // The terminal view listens to these and cannot rebuild while the tree
    // is being taken apart.
    final session = widget.session;
    WidgetsBinding.instance.addPostFrameCallback((_) => session.clearSearchHighlights());
    _query.dispose();
    _field.dispose();
    super.dispose();
  }

  void _onOutput() {
    if (_query.text.isEmpty) return;
    _stale = true;
    if (_terminal.buffer.lines.length > _followOutput) return;
    // Now and then, not at every chunk of a busy output.
    if (_refresh?.isActive ?? false) return;
    _refresh = Timer(const Duration(milliseconds: 500), () {
      if (mounted && _stale) _search(keepPlace: true);
    });
  }

  void _typed() {
    _pending?.cancel();
    if (_terminal.buffer.lines.length <= _searchAsYouType) {
      _search();
    } else {
      _pending = Timer(const Duration(milliseconds: 150), _search);
    }
  }

  /// Searches again. The current match becomes the lowest one (the most
  /// recent output), or with [keepPlace] stays the one it was, without
  /// moving the view.
  void _search({bool keepPlace = false}) {
    _pending?.cancel();
    _refresh?.cancel();
    _stale = false;
    final buffer = _terminal.buffer;
    final place = _place;
    final kept = keepPlace && place != null && buffer.ownsAnchor(place) ? place.offset : null;
    try {
      _matches = _terminal.search(
        _query.text,
        caseSensitive: _caseSensitive,
        wholeWord: _wholeWord,
        useRegex: _regex,
        maxResults: _most,
      );
      _error = null;
    } on FormatException catch (e) {
      _matches = const [];
      _error = e.message;
    }
    _current = _matches.isEmpty ? 0 : _matches.length - 1;
    if (kept != null) {
      // The first match at or after where the current one was.
      var low = 0;
      var high = _matches.length;
      while (low < high) {
        final mid = (low + high) ~/ 2;
        _matches[mid].range.normalized.begin.isBefore(kept) ? low = mid + 1 : high = mid;
      }
      if (low < _matches.length) _current = low;
    }
    _highlightTo = 0;
    _apply(reveal: !keepPlace);
  }

  void _apply({bool reveal = true}) {
    final controller = widget.session.controller;
    _place?.dispose();
    _place = null;
    if (_matches.isEmpty) {
      controller.clearSearchHighlights();
    } else {
      final buffer = _terminal.buffer;
      final match = _matches[_current].range.normalized;
      if (match.begin.y < buffer.lines.length) _place = buffer.createAnchorFromOffset(match.begin);
      if (_current < _highlightFrom || _current >= _highlightTo) {
        _highlightFrom = (_current - _highlighted ~/ 2).clamp(0, _matches.length);
        _highlightTo = (_highlightFrom + _highlighted).clamp(0, _matches.length);
        controller.setSearchHighlights(buffer, [
          for (final m in _matches.getRange(_highlightFrom, _highlightTo)) m.range,
        ], currentIndex: _current - _highlightFrom);
      } else {
        controller.setCurrentSearchHighlight(_current - _highlightFrom);
      }
      if (reveal) revealTerminalLine(widget.viewKey.currentState, match.begin.y);
    }
    setState(() {});
  }

  void _step(int d) {
    // Enter right after typing steps through the new query's matches, and
    // after more output through where the matches are now.
    if (_pending?.isActive ?? false) {
      _search();
    } else if (_stale) {
      _search(keepPlace: true);
    }
    if (_matches.isEmpty) return;
    _current = (_current + d) % _matches.length;
    _apply();
  }

  String get _status {
    if (_error != null) return 'Invalid pattern';
    if (_query.text.isEmpty) return '';
    if (_matches.isEmpty) return 'No results';
    return '${_current + 1} of ${_matches.length}${_matches.length >= _most ? '+' : ''}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Asked for again while open: back to the field, its text selected.
    ref.listen(terminalViewStateProvider.select((v) => v.findRequests), (_, _) {
      if (ref.read(terminalViewStateProvider).findRequestedFor == widget.session.id) _focusField();
    });
    Widget toggle(String label, bool value, String tip, ValueChanged<bool> set) => _FindToggle(
      label: label,
      value: value,
      tooltip: tip,
      onChanged: (v) {
        set(v);
        _search();
      },
    );
    return Container(
      height: Layout.isTouch(context) ? 46 : 38,
      padding: const EdgeInsets.symmetric(horizontal: Space.sm),
      decoration: BoxDecoration(
        color: theme.colorScheme.card,
        border: Border(bottom: BorderSide(color: theme.colorScheme.border)),
      ),
      child: Row(
        children: [
          _FindFieldBox(
            child: Focus(
              onKeyEvent: (_, e) {
                if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
                  widget.onClose();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: TextField(
                controller: _query,
                focusNode: _field,
                placeholder: const Text('Find'),
                onChanged: (_) => _typed(),
                onSubmitted: (_) {
                  _step(HardwareKeyboard.instance.isShiftPressed ? 1 : -1);
                  // Enter would otherwise leave the field.
                  _field.requestFocus();
                },
              ),
            ),
          ),
          toggle('Aa', _caseSensitive, 'Match case', (v) => _caseSensitive = v),
          toggle('ab', _wholeWord, 'Whole word', (v) => _wholeWord = v),
          toggle('.*', _regex, 'Regular expression', (v) => _regex = v),
          const SizedBox(width: Space.sm),
          Semantics(liveRegion: true, child: Text(_status, maxLines: 1).xSmall().muted()),
          if (!Layout.isPhone(context)) const Spacer(),
          IconAction(icon: LucideIcons.chevronUp, tooltip: 'Previous (Enter)', onPressed: () => _step(-1)),
          IconAction(icon: LucideIcons.chevronDown, tooltip: 'Next (Shift+Enter)', onPressed: () => _step(1)),
          IconAction(icon: LucideIcons.x, tooltip: 'Close (Esc)', onPressed: widget.onClose),
        ],
      ),
    );
  }
}

/// A find option (Match case, Whole word, Regular expression): focusable,
/// works with Enter and Space, shows a ring when focused, and marks the on
/// state with a border as well as a tint so it does not rest on colour alone.
class _FindToggle extends StatefulWidget {
  const _FindToggle({required this.label, required this.value, required this.tooltip, required this.onChanged});
  final String label;
  final bool value;
  final String tooltip;
  final ValueChanged<bool> onChanged;

  @override
  State<_FindToggle> createState() => _FindToggleState();
}

class _FindToggleState extends State<_FindToggle> {
  bool _focused = false;

  void _toggle() => widget.onChanged(!widget.value);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final on = widget.value;
    final accent = AppTheme.accentText(context);
    return Tooltip(
      tooltip: (_) => TooltipContainer(child: Text(widget.tooltip)),
      child: Semantics(
        button: true,
        toggled: on,
        label: widget.tooltip,
        excludeSemantics: true,
        onTap: _toggle,
        child: FocusableActionDetector(
          mouseCursor: SystemMouseCursors.click,
          onShowFocusHighlight: (v) => setState(() => _focused = v),
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (_) {
                _toggle();
                return null;
              },
            ),
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _toggle,
            child: Container(
              margin: const EdgeInsets.only(left: 2),
              constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
              decoration: BoxDecoration(
                color: on ? theme.colorScheme.primary.withValues(alpha: 0.25) : null,
                borderRadius: BorderRadius.circular(theme.radiusSm),
                border: _focused
                    ? Border.all(color: theme.colorScheme.ring, width: Targets.focusRingWidth)
                    : Border.all(color: on ? accent : const Color(0x00000000)),
              ),
              child: Text(
                widget.label,
                style: TextStyle(
                  fontSize: 12,
                  fontFamily: monoFont,
                  color: on ? theme.colorScheme.foreground : theme.colorScheme.mutedForeground,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
