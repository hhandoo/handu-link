import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../file_source.dart';

/// The folders from the top down to [dir], each with the text to show.
/// Below [FileSource.root], when there is one: the levels above are not the
/// user's to see.
List<({String name, String path})> pathCrumbs(FileSource source, String dir) {
  final ctx = source.pathContext;
  final root = source.root;
  if (root != null) {
    final out = [(name: ctx.basename(root), path: root)];
    if (!ctx.isWithin(root, dir)) return out;
    for (final part in ctx.split(p.relative(dir, from: root))) {
      out.add((name: part, path: ctx.join(out.last.path, part)));
    }
    return out;
  }
  final out = <({String name, String path})>[];
  for (final part in ctx.split(dir)) {
    out.add((name: part, path: out.isEmpty ? part : ctx.join(out.last.path, part)));
  }
  return out;
}

/// Where the pane is, as a button for each folder on the way there. The
/// path can be typed instead: [editing] shows it as a field.
class PathBar extends StatefulWidget {
  const PathBar({
    super.key,
    required this.source,
    required this.dir,
    required this.editing,
    required this.onOpen,
    required this.onSubmit,
    required this.onEdit,
    required this.onEditDone,
  });

  final FileSource? source;
  final String? dir;
  final bool editing;
  final ValueChanged<String> onOpen;

  /// A typed path, as typed.
  final ValueChanged<String> onSubmit;

  /// Null where paths are not typed (the app's own folder on a phone).
  final VoidCallback? onEdit;
  final VoidCallback onEditDone;

  @override
  State<PathBar> createState() => _PathBarState();
}

class _PathBarState extends State<PathBar> {
  // Filled only when editing starts, so that a listing that arrives
  // meanwhile never changes what is being typed.
  final _field = TextEditingController();
  final _focus = FocusNode(debugLabel: 'file-path');
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus && widget.editing) widget.onEditDone();
    });
    if (widget.editing) _startEditing();
  }

  @override
  void didUpdateWidget(PathBar old) {
    super.didUpdateWidget(old);
    if (widget.editing && !old.editing) _startEditing();
    if (widget.dir != old.dir) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(0);
      });
    }
  }

  void _startEditing() {
    final text = widget.dir ?? '';
    _field.value = TextEditingValue(
      text: text,
      selection: TextSelection(baseOffset: 0, extentOffset: text.length),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final source = widget.source;
    final dir = widget.dir;
    if (widget.editing) {
      return CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onEditDone},
        child: Semantics(
          label: 'Folder path',
          child: TextField(
            controller: _field,
            focusNode: _focus,
            placeholder: const Text('Folder path'),
            style: const TextStyle(fontFamily: monoFont, fontSize: 12),
            onSubmitted: widget.onSubmit,
          ),
        ),
      );
    }
    if (source == null || dir == null) return const SizedBox.shrink();
    final crumbs = pathCrumbs(source, dir);
    final separator = source.pathContext.separator;
    return LayoutBuilder(
      builder: (context, box) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        // The empty part of the bar; Edit path does the same for the
        // keyboard and screen readers.
        excludeFromSemantics: true,
        onTap: widget.onEdit,
        child: SingleChildScrollView(
          controller: _scroll,
          // From the end: the folder on show matters most when they do not
          // all fit.
          reverse: true,
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: box.maxWidth),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (i, c) in crumbs.indexed) ...[
                  if (i > 0 && !(i == 1 && crumbs.first.name.endsWith(separator)))
                    ExcludeSemantics(child: Icon(LucideIcons.chevronRight, size: 12, color: cs.mutedForeground)),
                  PressableRow(
                    label: i == crumbs.length - 1 ? 'This folder, ${printable(c.name)}' : 'Open ${printable(c.name)}',
                    selected: i == crumbs.length - 1,
                    onPressed: () => widget.onOpen(c.path),
                    builder: (context, state) => Container(
                      constraints: BoxConstraints(
                        minWidth: Layout.isTouch(context) ? Targets.minTouch : Targets.minDesktop,
                        maxWidth: 240,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: Space.xs + 2),
                      decoration: BoxDecoration(
                        color: state.highlight ? cs.muted : null,
                        borderRadius: BorderRadius.circular(Theme.of(context).radiusSm),
                      ),
                      child: Center(
                        widthFactor: 1,
                        child: Text(
                          printable(c.name),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: monoFont,
                            fontSize: 12,
                            color: i == crumbs.length - 1 ? cs.foreground : cs.mutedForeground,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
