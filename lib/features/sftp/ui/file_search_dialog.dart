import 'dart:async';

import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/widgets/common.dart';
import '../file_search.dart';
import '../file_source.dart';
import '../folder_walk.dart';
import 'file_rows.dart';

/// Searches [dir] and everything below it by name. Returns the result to
/// show in its folder, or null when the user closes the search, which also
/// stops it.
Future<FileSearchHit?> showFileSearch(
  BuildContext context,
  FileSource source,
  String dir, {
  required String shownDir,
  int maxHits = 1000,
}) => showAppDialog<FileSearchHit>(
  context,
  (_) => _FileSearchDialog(source: source, dir: dir, shownDir: shownDir, maxHits: maxHits),
);

class _FileSearchDialog extends StatefulWidget {
  const _FileSearchDialog({required this.source, required this.dir, required this.shownDir, required this.maxHits});
  final FileSource source;
  final String dir;
  final String shownDir;
  final int maxHits;

  @override
  State<_FileSearchDialog> createState() => _FileSearchDialogState();
}

class _FileSearchDialogState extends State<_FileSearchDialog> {
  final _query = TextEditingController();
  SizeCancellation? _cancel;
  bool _stopped = false;
  var _hits = <FileSearchHit>[];
  FileSearchResult? _result;

  @override
  void dispose() {
    _cancel?.cancel();
    _query.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final query = _query.text.trim();
    if (query.isEmpty) return;
    _cancel?.cancel();
    final cancel = _cancel = SizeCancellation();
    final hits = <FileSearchHit>[];
    setState(() {
      _stopped = false;
      _hits = hits;
      _result = const FileSearchResult(running: true, folders: 0, unreadable: []);
    });
    void show(FileSearchResult r) {
      // A newer search has taken over, or the dialog is closed.
      if (mounted && identical(_cancel, cancel)) setState(() => _result = r);
    }

    show(
      await searchFolder(
        widget.source.sizeWalker,
        widget.dir,
        query,
        hits: hits,
        cancellation: cancel,
        maxHits: widget.maxHits,
        onProgress: show,
      ),
    );
  }

  void _stop() {
    _cancel?.cancel();
    setState(() => _stopped = true);
  }

  String get _status {
    final r = _result!;
    final found = plural(_hits.length, 'result');
    final looked = 'in ${plural(r.folders, 'folder')}';
    if (r.running) return _stopped ? 'Stopping…' : 'Searching… $found $looked';
    return [
      if (r.limited) 'The first $found; search for more of the name to see fewer.' else '$found $looked.',
      if (_stopped) 'Stopped before the end.',
      if (r.unreadable.isNotEmpty) '${plural(r.unreadable.length, 'folder')} could not be read.',
    ].join(' ');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final r = _result;
    final running = r?.running ?? false;
    return AppDialog(
      title: 'Search in ${printable(widget.shownDir)}',
      subtitle: 'Looks at the names of files and folders, in all folders below too.',
      icon: LucideIcons.folderSearch,
      width: 640,
      actions: [OutlineButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Semantics(
                  label: 'Name to search for',
                  child: TextField(
                    controller: _query,
                    autofocus: true,
                    placeholder: const Text('Part of a name, or *.log'),
                    onSubmitted: (_) => unawaited(_search()),
                  ),
                ),
              ),
              const SizedBox(width: Space.sm),
              if (running)
                OutlineButton(onPressed: _stopped ? null : _stop, child: const Text('Stop'))
              else
                PrimaryButton(onPressed: () => unawaited(_search()), child: const Text('Search')),
            ],
          ),
          const SizedBox(height: Space.sm),
          if (r != null && r.error != null)
            ErrorPanel(message: r.error!, onRetry: () => unawaited(_search()))
          else if (r != null) ...[
            Semantics(liveRegion: true, child: Text(_status, style: fileFigures).xSmall().muted()),
            const SizedBox(height: Space.sm),
            if (running) const LinearProgressIndicator(minHeight: 2),
            SizedBox(
              height: 300,
              child: ListView.builder(
                itemCount: _hits.length,
                itemBuilder: (context, i) => _hit(context, cs, _hits[i]),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _hit(BuildContext context, ColorScheme cs, FileSearchHit h) {
    final e = FileEntry(
      name: h.entry.name,
      path: h.path,
      isDirectory: h.entry.kind == SizeWalkKind.directory,
      isSymlink: h.entry.kind == SizeWalkKind.symlink,
      size: h.entry.kind == SizeWalkKind.file ? h.entry.size : null,
    );
    final below = widget.source.pathContext.relative(h.dir, from: widget.dir);
    final folder = below == '.' ? 'This folder' : printable(below);
    return PressableRow(
      label: '${fileRowLabel(e)}, in $folder. Show in folder',
      onPressed: () => Navigator.of(context).pop(h),
      builder: (context, state) => Container(
        padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs + 2),
        color: state.highlight ? cs.muted : null,
        child: Row(
          children: [
            Icon(fileIcon(e), size: 16, color: fileIconColor(cs, e)),
            const SizedBox(width: Space.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  FileName(e),
                  Text(folder, maxLines: 1, overflow: TextOverflow.ellipsis).xSmall().muted(),
                ],
              ),
            ),
            if (e.size != null) ...[
              const SizedBox(width: Space.sm),
              Text(formatBytes(e.size!), style: fileFigures).xSmall().muted(),
            ],
          ],
        ),
      ),
    );
  }
}
