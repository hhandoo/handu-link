import 'dart:async';

import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/widgets/common.dart';
import '../file_preview.dart';
import '../file_source.dart';
import '../folder_walk.dart';

/// Shows the start of a text file or a picture, read only. [note] says why
/// that is all, when something else was asked for.
Future<void> showFilePreview(BuildContext context, FileSource source, FileEntry entry, {String? note}) =>
    showAppDialog<void>(context, (_) => _FilePreviewDialog(source: source, entry: entry, note: note));

class _FilePreviewDialog extends StatefulWidget {
  const _FilePreviewDialog({required this.source, required this.entry, this.note});
  final FileSource source;
  final FileEntry entry;
  final String? note;

  @override
  State<_FilePreviewDialog> createState() => _FilePreviewDialogState();
}

class _FilePreviewDialogState extends State<_FilePreviewDialog> {
  FilePreview? _preview;
  AppException? _error;

  /// A picture may take long to arrive; nobody wants the rest once this is
  /// closed.
  final _reading = SizeCancellation();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _reading.cancel();
    if (_preview case ImagePreview(:final image)) image.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final preview = await loadPreview(widget.source, widget.entry, cancel: _reading);
      if (!mounted) {
        if (preview is ImagePreview) preview.image.dispose();
        return;
      }
      setState(() => _preview = preview);
    } on Object catch (e) {
      if (mounted) setState(() => _error = AppException.from(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.entry;
    final error = _error;
    final height = MediaQuery.sizeOf(context).height * 0.6;
    final facts = [
      if (e.size != null && !e.isSymlink) formatBytes(e.size!),
      if (e.modified != null) formatDateTime(e.modified!),
      if (_preview case ImagePreview(:final width, :final height)) '$width × $height pixels',
    ];
    return AppDialog(
      title: printable(e.name),
      subtitle: facts.isEmpty ? null : facts.join('   '),
      icon: LucideIcons.eye,
      width: 860,
      actions: [
        if (_preview case TextPreview(:final text))
          OutlineButton(onPressed: () => copyText(context, text, 'Text copied'), child: const Text('Copy text')),
        PrimaryButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: Space.md,
        children: [
          if (widget.note case final note?) NoticePanel(message: note),
          _content(context, error, height),
        ],
      ),
    );
  }

  Widget _content(BuildContext context, AppException? error, double height) {
    final e = widget.entry;
    final cs = Theme.of(context).colorScheme;
    return error != null
        ? ErrorPanel(message: error.message, hint: error.hint, onRetry: () => unawaited(_load()))
        : switch (_preview) {
            null => const SizedBox(height: 160, child: LoadingState()),
            NoPreview(:final reason) => Padding(
              padding: const EdgeInsets.symmetric(vertical: Space.lg),
              child: Text(reason).muted(),
            ),
            ImagePreview(:final image) => ConstrainedBox(
              constraints: BoxConstraints(maxHeight: height),
              child: Semantics(
                image: true,
                label: 'Picture ${printable(e.name)}',
                child: RawImage(image: image, fit: BoxFit.scaleDown),
              ),
            ),
            TextPreview(:final text, :final cut) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (cut)
                  Padding(
                    padding: const EdgeInsets.only(bottom: Space.sm),
                    child: Text('The first ${formatBytes(PreviewLimits.text)} of the file.').small().muted(),
                  ),
                Container(
                  height: height,
                  decoration: BoxDecoration(
                    border: Border.all(color: cs.border),
                    borderRadius: BorderRadius.circular(Theme.of(context).radiusMd),
                  ),
                  child: _TextLines(text: text),
                ),
              ],
            ),
          };
  }
}

/// Text as a list of lines, so only those on screen are laid out: a
/// megabyte in one text widget takes seconds.
class _TextLines extends StatefulWidget {
  const _TextLines({required this.text});
  final String text;

  @override
  State<_TextLines> createState() => _TextLinesState();
}

class _TextLinesState extends State<_TextLines> {
  late final List<String> _lines = _split(widget.text);
  final _focus = FocusNode(debugLabel: 'preview-text');

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  /// Longer lines are broken: one line of a megabyte (minified code) is as
  /// slow as a megabyte of them.
  static const _maxLine = 2000;

  static List<String> _split(String text) => [
    for (final line in text.split('\n'))
      if (line.length <= _maxLine)
        line
      else
        for (var i = 0; i < line.length; i += _maxLine)
          line.substring(i, i + _maxLine > line.length ? line.length : i + _maxLine),
  ];

  @override
  Widget build(BuildContext context) => SelectableRegion(
    focusNode: _focus,
    selectionControls: emptyTextSelectionControls,
    child: ListView.builder(
      padding: const EdgeInsets.all(Space.md),
      itemCount: _lines.length,
      itemBuilder: (context, i) => Text(
        _lines[i].isEmpty ? ' ' : _lines[i],
        style: const TextStyle(fontFamily: monoFont, fontSize: 12, height: 1.4),
      ),
    ),
  );
}
