import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';

/// The text of an editor, with one range (the match found) marked.
class TextEditorController extends TextEditingController {
  TextRange? _highlight;
  TextRange? get highlight => _highlight;
  set highlight(TextRange? range) {
    if (range == _highlight) return;
    _highlight = range;
    notifyListeners();
  }

  /// The line and column of the cursor, from 1; the column in characters as
  /// they are seen.
  (int, int) get position {
    final at = selection.isValid ? selection.extentOffset.clamp(0, text.length) : 0;
    var line = 1;
    var start = 0;
    for (var i = text.indexOf('\n'); i >= 0 && i < at; i = text.indexOf('\n', i + 1)) {
      line++;
      start = i + 1;
    }
    return (line, text.substring(start, at).characters.length + 1);
  }

  String? _measured;
  int _lines = 1;
  int _columns = 0;

  void _measure() {
    if (identical(_measured, text)) return;
    _measured = text;
    _lines = 1;
    _columns = 0;
    var width = 0;
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x0A) {
        _lines++;
        _columns = math.max(_columns, width);
        width = 0;
      } else {
        // Room to spare for tabs and for wide characters.
        width += c == 0x09 ? 8 : (c < 0x300 ? 1 : 2);
      }
    }
    _columns = math.max(_columns, width);
  }

  int get lineCount {
    _measure();
    return _lines;
  }

  /// The most columns a line can take.
  int get columns {
    _measure();
    return _columns;
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final mark = _highlight;
    if (mark == null || mark.end > text.length || value.isComposingRangeValid && withComposing) {
      return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    }
    return TextSpan(
      style: style,
      children: [
        TextSpan(text: mark.textBefore(text)),
        TextSpan(
          text: mark.textInside(text),
          style: TextStyle(backgroundColor: Theme.of(context).colorScheme.primary.withValues(alpha: 0.35)),
        ),
        TextSpan(text: mark.textAfter(text)),
      ],
    );
  }
}

/// A plain text field for whole files: fixed-width text, line numbers while
/// lines are not wrapped, and a Tab key that types a tab.
class TextEditorField extends StatefulWidget {
  const TextEditorField({
    super.key,
    required this.controller,
    required this.undoController,
    required this.focusNode,
    required this.wrap,
    required this.label,
  });
  final TextEditorController controller;
  final UndoHistoryController undoController;
  final FocusNode focusNode;
  final bool wrap;

  /// Its name for screen readers.
  final String label;

  @override
  State<TextEditorField> createState() => TextEditorFieldState();
}

class TextEditorFieldState extends State<TextEditorField> {
  final _field = GlobalKey<TextFieldState>();
  final _vertical = ScrollController();
  final _horizontal = ScrollController();

  static const _fontSize = 13.0;
  static const _lineHeight = 1.4;
  static const _padding = 8.0;

  /// A longer line takes ages to draw unless it is wrapped (minified code is
  /// often a single one).
  static const _longestLine = 10000;

  @override
  void dispose() {
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  /// Scrolls to the character at [offset].
  void reveal(int offset) =>
      _field.currentState?.editableTextKey.currentState?.bringIntoView(TextPosition(offset: offset));

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.tab ||
        !widget.focusNode.hasPrimaryFocus ||
        keyboard.isShiftPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final value = widget.controller.value;
    // While an input method is composing, the key is its own.
    if (value.isComposingRangeValid || !value.selection.isValid) return KeyEventResult.ignored;
    widget.controller.value = value.replaced(value.selection, '\t');
    return KeyEventResult.handled;
  }

  /// Text from elsewhere comes with line ends of its own.
  static final _plainBreaks = TextInputFormatter.withFunction((_, now) {
    if (!now.text.contains('\r')) return now;
    String plain(String s) => s.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    int at(int offset) => offset < 0 ? offset : plain(now.text.substring(0, offset)).length;
    return TextEditingValue(
      text: plain(now.text),
      selection: now.selection.copyWith(
        baseOffset: at(now.selection.baseOffset),
        extentOffset: at(now.selection.extentOffset),
      ),
    );
  });

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => LayoutBuilder(builder: _layout),
  );

  Widget _layout(BuildContext context, BoxConstraints box) {
    final cs = Theme.of(context).colorScheme;
    final scaler = MediaQuery.textScalerOf(context);
    const style = TextStyle(fontFamily: monoFont, fontSize: _fontSize, height: _lineHeight);
    // Every line the same height, whatever font its characters come from, so
    // that the numbers beside them stay in step.
    final strut = StrutStyle.fromTextStyle(style, forceStrutHeight: true);
    final cell = TextPainter(
      text: const TextSpan(text: '0', style: style),
      strutStyle: strut,
      textScaler: scaler,
      textDirection: TextDirection.ltr,
    )..layout();
    final charWidth = cell.width;
    final lineHeight = cell.height;
    cell.dispose();

    final wrap = widget.wrap || widget.controller.columns > _longestLine;
    final lines = widget.controller.lineCount;
    final gutter = wrap ? 0.0 : charWidth * math.max(3, '$lines'.length) + _padding * 2;
    final room = math.max(0.0, box.maxWidth - gutter);
    final width = wrap ? room : math.max(room, (widget.controller.columns + 2) * charWidth + _padding * 2);

    final field = Focus(
      onKeyEvent: _onKey,
      canRequestFocus: false,
      skipTraversal: true,
      child: Semantics(
        label: widget.label,
        child: TextField(
          key: _field,
          controller: widget.controller,
          undoController: widget.undoController,
          focusNode: widget.focusNode,
          scrollController: _vertical,
          expands: true,
          maxLines: null,
          minLines: null,
          textAlignVertical: TextAlignVertical.top,
          textDirection: TextDirection.ltr,
          style: style,
          strutStyle: strut,
          padding: const EdgeInsets.all(_padding),
          border: const Border(),
          decoration: const BoxDecoration(),
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          // The file is what is typed, nothing else; and it may hold secrets,
          // which keyboards must not learn.
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          inputFormatters: [_plainBreaks],
          // Keeps the keyboard after a click on a button or beside the editor,
          // so that Ctrl+S goes on working.
          onTapOutside: (_) {},
        ),
      ),
    );
    final scrolling = ScrollConfiguration(
      // Its own bar would be at the end of the longest line.
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: SingleChildScrollView(
        controller: _horizontal,
        scrollDirection: Axis.horizontal,
        physics: wrap ? const NeverScrollableScrollPhysics() : null,
        child: SizedBox(width: width, height: box.maxHeight, child: field),
      ),
    );
    return Container(
      decoration: BoxDecoration(
        color: cs.background,
        border: Border(top: BorderSide(color: cs.border)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!wrap)
            ExcludeSemantics(
              child: SizedBox(
                width: gutter,
                child: ClipRect(
                  child: CustomPaint(
                    painter: LineNumberPainter(
                      scroll: _vertical,
                      lines: lines,
                      lineHeight: lineHeight,
                      top: _padding,
                      style: style.copyWith(color: cs.mutedForeground),
                      scaler: scaler,
                    ),
                  ),
                ),
              ),
            ),
          Expanded(
            child: Scrollbar(
              controller: _vertical,
              notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
              child: Scrollbar(
                controller: _horizontal,
                notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
                child: scrolling,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The numbers of the lines on screen, moving with the text.
class LineNumberPainter extends CustomPainter {
  LineNumberPainter({
    required this.scroll,
    required this.lines,
    required this.lineHeight,
    required this.top,
    required this.style,
    required this.scaler,
  }) : super(repaint: scroll);

  final ScrollController scroll;
  final int lines;
  final double lineHeight;
  final double top;
  final TextStyle style;
  final TextScaler scaler;

  @override
  void paint(Canvas canvas, Size size) {
    final offset = scroll.hasClients ? scroll.offset : 0.0;
    final first = math.max(0, (offset - top) ~/ lineHeight);
    final last = math.min(lines - 1, (offset + size.height) ~/ lineHeight);
    for (var i = first; i <= last; i++) {
      final number = TextPainter(
        text: TextSpan(text: '${i + 1}', style: style),
        strutStyle: StrutStyle.fromTextStyle(style, forceStrutHeight: true),
        textScaler: scaler,
        textDirection: TextDirection.ltr,
      )..layout();
      number.paint(canvas, Offset(size.width - top - number.width, top + i * lineHeight - offset));
      number.dispose();
    }
  }

  @override
  bool shouldRepaint(LineNumberPainter old) =>
      old.scroll != scroll ||
      old.lines != lines ||
      old.lineHeight != lineHeight ||
      old.style != style ||
      old.scaler != scaler;
}
