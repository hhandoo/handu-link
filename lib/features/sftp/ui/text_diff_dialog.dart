import 'dart:async';
import 'dart:isolate';

import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/widgets/common.dart';
import '../file_source.dart';
import '../text_diff.dart';
import 'transfer_conflicts.dart' show thisDevice;

/// Shows how the text of a file on this computer differs from that of one
/// on the server, read only.
Future<void> showTextDiff(
  BuildContext context, {
  required FileSource local,
  required String localPath,
  required FileSource remote,
  required String remotePath,
}) => showAppDialog<void>(
  context,
  (_) => TextDiffDialog(local: local, localPath: localPath, remote: remote, remotePath: remotePath),
);

class TextDiffDialog extends StatefulWidget {
  const TextDiffDialog({
    super.key,
    required this.local,
    required this.localPath,
    required this.remote,
    required this.remotePath,
  });
  final FileSource local;
  final String localPath;
  final FileSource remote;
  final String remotePath;

  @override
  State<TextDiffDialog> createState() => _TextDiffDialogState();
}

/// A row of the list: a line, a further piece of a long one, or a number of
/// equal lines left out.
typedef _Row = ({DiffLine? line, String text, bool isFirst, int hidden});

class _TextDiffDialogState extends State<TextDiffDialog> {
  TextDiff? _diff;
  AppException? _error;
  bool _onlyChanges = true;
  List<_Row> _rows = const [];

  /// Equal lines shown around each change.
  static const _around = 3;

  /// Longer lines are broken: one of a megabyte takes seconds to lay out.
  static const _maxLine = 2000;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final (mine, theirs) = await (
        widget.local.read(widget.localPath, limit: maxDiffBytes + 1),
        widget.remote.read(widget.remotePath, limit: maxDiffBytes + 1),
      ).wait;
      final before = diffText(mine, widget.local.pathContext.basename(widget.localPath));
      final after = diffText(theirs, widget.remote.pathContext.basename(widget.remotePath));
      final diff = await _compare(before, after);
      if (!mounted) return;
      setState(() {
        _diff = diff;
        _rows = _rowsOf(diff);
      });
    } on ParallelWaitError<Object?, (AsyncError?, AsyncError?)> catch (e) {
      final (mine, theirs) = e.errors;
      if (mounted) setState(() => _error = AppException.from((mine ?? theirs)!.error));
    } on Object catch (e) {
      if (mounted) setState(() => _error = AppException.from(e));
    }
  }

  /// Away from the interface, which a large file would hold up.
  static Future<TextDiff> _compare(String before, String after) => Isolate.run(() => diffTexts(before, after));

  List<_Row> _rowsOf(TextDiff diff) {
    final lines = diff.lines;
    // How far each line is from a change.
    final near = List.filled(lines.length, !_onlyChanges);
    if (_onlyChanges) {
      for (final order in [
        Iterable<int>.generate(lines.length),
        Iterable<int>.generate(lines.length).toList().reversed,
      ]) {
        var since = _around + 1;
        for (final i in order) {
          since = lines[i].mark == DiffMark.same ? since + 1 : 0;
          if (since <= _around) near[i] = true;
        }
      }
    }
    final rows = <_Row>[];
    var hidden = 0;
    void gap() {
      if (hidden > 0) rows.add((line: null, text: '', isFirst: true, hidden: hidden));
      hidden = 0;
    }

    for (final (i, line) in lines.indexed) {
      if (!near[i]) {
        hidden++;
        continue;
      }
      gap();
      for (var at = 0; at == 0 || at < line.text.length; at += _maxLine) {
        final end = at + _maxLine;
        final piece = line.text.substring(at, end > line.text.length ? line.text.length : end);
        rows.add((line: line, text: piece, isFirst: at == 0, hidden: 0));
      }
    }
    gap();
    return rows;
  }

  String _status(TextDiff diff) {
    if (diff.removed == 0 && diff.added == 0) return diff.note ?? 'The files are the same.';
    return [
      '${plural(diff.removed, 'line')} only here, ${plural(diff.added, 'line')} only on the server.',
      if (!diff.isExact) 'The files have too little in common to match every line.',
      ?diff.note,
    ].join(' ');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final diff = _diff, error = _error;
    final changed = diff != null && (diff.removed > 0 || diff.added > 0);
    return AppDialog(
      title: 'Compare ${printable(widget.local.pathContext.basename(widget.localPath))}',
      subtitle:
          '- on $thisDevice: ${printable(widget.localPath)}\n'
          '+ on the server: ${printable(widget.remotePath)}',
      icon: LucideIcons.fileDiff,
      width: 960,
      actions: [PrimaryButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))],
      child: error != null
          ? ErrorPanel(message: error.message, hint: error.hint, onRetry: () => unawaited(_load()))
          : diff == null
          ? const SizedBox(height: 160, child: LoadingState())
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Semantics(liveRegion: true, child: Text(_status(diff)).small()),
                if (changed) ...[
                  const SizedBox(height: Space.sm),
                  ToggleSemantics(
                    child: Checkbox(
                      state: _onlyChanges ? CheckboxState.checked : CheckboxState.unchecked,
                      onChanged: (s) => setState(() {
                        _onlyChanges = s == CheckboxState.checked;
                        _rows = _rowsOf(diff);
                      }),
                      trailing: Flexible(child: const Text('Show only the changes').small()),
                    ),
                  ),
                  const SizedBox(height: Space.sm),
                  Container(
                    height: MediaQuery.sizeOf(context).height * 0.5,
                    decoration: BoxDecoration(
                      border: Border.all(color: theme.colorScheme.border),
                      borderRadius: BorderRadius.circular(theme.radiusMd),
                    ),
                    child: ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: Space.xs),
                      itemCount: _rows.length,
                      itemBuilder: (context, i) => _row(context, _rows[i]),
                    ),
                  ),
                ],
              ],
            ),
    );
  }

  Widget _row(BuildContext context, _Row row) {
    final line = row.line;
    if (line == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
        child: Text('${plural(row.hidden, 'equal line')} not shown').xSmall().muted(),
      );
    }
    final brightness = Theme.of(context).brightness;
    final color = switch (line.mark) {
      DiffMark.same => null,
      DiffMark.removed => StatusColors.danger,
      DiffMark.added => StatusColors.success,
    };
    final style = TextStyle(
      fontFamily: monoFont,
      fontSize: 12,
      height: 1.4,
      color: color == null ? null : StatusColors.text(color, brightness),
    );
    final number = '${line.before ?? line.after}';
    final where = switch (line.mark) {
      DiffMark.same => 'Line $number',
      DiffMark.removed => 'Only here, line $number',
      DiffMark.added => 'Only on the server, line $number',
    };
    return Semantics(
      container: true,
      label: '$where: ${row.text}',
      excludeSemantics: true,
      child: Container(
        color: color?.withValues(alpha: 0.1),
        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: MediaQuery.textScalerOf(context).scale(48),
              child: Text(
                row.isFirst ? number : '',
                textAlign: TextAlign.end,
                maxLines: 1,
                style: style.copyWith(color: Theme.of(context).colorScheme.mutedForeground),
              ),
            ),
            SizedBox(
              width: MediaQuery.textScalerOf(context).scale(24),
              child: Text(line.mark.sign, textAlign: TextAlign.center, style: style),
            ),
            Expanded(child: Text(row.text.isEmpty ? ' ' : row.text, style: style)),
          ],
        ),
      ),
    );
  }
}
