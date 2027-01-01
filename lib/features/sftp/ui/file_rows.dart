import 'dart:math' as math;

import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../domain/entities/app_settings.dart';
import '../../../shared/widgets/common.dart';
import '../directory_size.dart';
import '../file_sort.dart';
import '../file_source.dart';

/// Numbers that keep their width, so sizes and dates line up in a column.
const fileFigures = TextStyle(fontFeatures: [FontFeature.tabularFigures()]);

/// How strongly a selected row is tinted with the accent. Light enough that
/// the row's muted text (date, permissions, owner) keeps 4.5:1 for every
/// accent in both themes; the accent bar marks the selection as well.
const fileRowSelectedTint = 0.12;

/// The width of the accent bar on a selected row.
const selectedEdge = 2.0;

final _byType = <String, IconData>{
  for (final e in ['.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.svg', '.ico', '.tif', '.tiff', '.heic', '.avif'])
    e: LucideIcons.fileImage,
  for (final e in ['.zip', '.tar', '.gz', '.tgz', '.bz2', '.xz', '.zst', '.7z', '.rar', '.deb', '.rpm', '.jar', '.iso'])
    e: LucideIcons.fileArchive,
  for (final e in ['.txt', '.md', '.log', '.rst', '.pdf', '.doc', '.docx', '.odt', '.rtf']) e: LucideIcons.fileText,
  for (final e in ['.csv', '.tsv', '.xls', '.xlsx', '.ods']) e: LucideIcons.fileSpreadsheet,
  for (final e in ['.sh', '.bash', '.zsh', '.fish', '.ps1', '.bat', '.cmd']) e: LucideIcons.fileTerminal,
  for (final e in [
    '.c', '.h', '.cc', '.cpp', '.hpp', '.cs', '.css', '.dart', '.go', '.html', '.htm', '.java', '.js', '.jsx', '.kt', //
    '.lua', '.php', '.pl', '.py', '.rb', '.rs', '.scss', '.sql', '.swift', '.ts', '.tsx', '.vue', '.xml',
  ])
    e: LucideIcons.fileCode,
  for (final e in ['.conf', '.cfg', '.ini', '.env', '.json', '.yaml', '.yml', '.toml', '.service', '.properties'])
    e: LucideIcons.fileCog,
  for (final e in ['.pem', '.key', '.crt', '.cer', '.pub', '.p12', '.pfx', '.gpg', '.asc', '.ppk'])
    e: LucideIcons.fileKey,
  for (final e in ['.mp3', '.wav', '.flac', '.ogg', '.m4a', '.aac']) e: LucideIcons.fileMusic,
  for (final e in ['.mp4', '.mkv', '.mov', '.avi', '.webm', '.m4v']) e: LucideIcons.fileVideo,
  for (final e in ['.db', '.sqlite', '.sqlite3']) e: LucideIcons.database,
};

/// The icon for an entry's kind and, for a file, its type.
IconData fileIcon(FileEntry e) {
  if (e.isBroken) return LucideIcons.link2Off;
  if (e.isDirectory) return e.isSymlink ? LucideIcons.folderSymlink : LucideIcons.folder;
  if (e.isSymlink) return LucideIcons.fileSymlink;
  if (e.isSpecial) return LucideIcons.plug;
  return _byType[fileType(e)] ?? LucideIcons.file;
}

/// Folders and files told apart by their icon, in quiet colours: the
/// accent stays for the selection.
Color fileIconColor(ColorScheme cs, FileEntry e) =>
    e.isDirectory ? cs.mutedForeground : cs.mutedForeground.withValues(alpha: 0.7);

/// What a screen reader says for a row: its kind, name and, for a file,
/// its size, or for a link where it points.
String fileRowLabel(FileEntry e) {
  final kind = switch (e) {
    _ when e.isBroken => 'Broken link',
    _ when e.isSymlink => e.isDirectory ? 'Link to folder' : 'Link',
    _ => e.isDirectory ? 'Folder' : 'File',
  };
  final target = e.linkTarget == null ? '' : ', to ${printable(e.linkTarget!)}';
  final size = !e.isDirectory && e.size != null ? ', ${formatBytes(e.size!)}' : '';
  return '$kind ${printable(e.name)}$target$size';
}

/// The mode as `ls -l` draws it, with the letter for the kind of entry.
String fileModeText(FileEntry e) =>
    e.mode == null ? '' : '${e.isSymlink ? 'l' : (e.isDirectory ? 'd' : '-')}${formatPermissions(e.mode)}';

/// A selected row: a stronger tint plus a bar in the accent along its
/// leading edge, so the selection does not rest on colour alone.
BoxDecoration fileRowDecoration(BuildContext context, {required bool selected, Color? rest}) {
  final cs = Theme.of(context).colorScheme;
  return selected
      ? BoxDecoration(
          color: cs.primary.withValues(alpha: fileRowSelectedTint),
          border: Border(
            left: BorderSide(color: AppTheme.accentText(context), width: selectedEdge),
          ),
        )
      : BoxDecoration(color: rest);
}

/// The name, with a link's target after it. Text from the server cannot
/// break the line or turn its reading direction round.
class FileName extends StatelessWidget {
  const FileName(this.entry, {super.key});
  final FileEntry entry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final e = entry;
    final name = Text(
      printable(e.name),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: TypeScale.body, color: e.isHidden ? cs.mutedForeground : null),
    );
    final target = e.linkTarget;
    if (target == null) return name;
    return Row(
      children: [
        Flexible(child: name),
        const SizedBox(width: Space.sm),
        Flexible(
          child: Text(
            '→ ${printable(target)}${e.isBroken ? ' (missing)' : ''}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: TypeScale.caption,
              color: e.isBroken ? AppTheme.destructiveText(context) : cs.mutedForeground,
            ),
          ),
        ),
      ],
    );
  }
}

/// Which columns a list this wide has room for. The name keeps the room it
/// needs; the owner goes first, then permissions, then the date.
class FileColumns {
  const FileColumns._({required this.modified, required this.permissions, required this.owner});

  factory FileColumns.fit(double width, {required bool permissions, required bool owner, required TextScaler scaler}) {
    // Wider text needs wider columns, up to where they would only push the
    // others out.
    final scale = math.min(scaler.scale(12) / 12, 1.5);
    var room = width - 2 * Space.md - (_nameWidth + _sizeWidth + Space.md) * scale;
    bool take(double w) {
      final fits = room >= w * scale;
      room = fits ? room - w * scale : 0;
      return fits;
    }

    final showDate = take(_dateWidth);
    final showMode = permissions && take(_modeWidth);
    return FileColumns._(modified: showDate, permissions: showMode, owner: owner && showMode && take(_ownerWidth));
  }

  final bool modified;
  final bool permissions;
  final bool owner;

  static const _nameWidth = 130.0;
  static const _sizeWidth = 80.0;
  static const _dateWidth = 120.0;
  static const _modeWidth = 82.0;
  static const _ownerWidth = 130.0;

  /// The cells after the name, each in its column; an empty list of
  /// children leaves the columns blank.
  List<Widget> cells(
    BuildContext context, {
    required Widget size,
    required Widget modified,
    required Widget permissions,
    required Widget owner,
  }) {
    final scale = math.min(MediaQuery.textScalerOf(context).scale(12) / 12, 1.5);
    return [
      SizedBox(width: _sizeWidth * scale, child: size),
      if (this.modified) ...[SizedBox(width: Space.md * scale), SizedBox(width: _dateWidth * scale, child: modified)],
      if (this.permissions) SizedBox(width: _modeWidth * scale, child: permissions),
      if (this.owner) SizedBox(width: _ownerWidth * scale, child: owner),
    ];
  }
}

/// The column headings; Name, Size and Modified sort the list.
class FileListHeader extends StatelessWidget {
  const FileListHeader({
    super.key,
    required this.columns,
    required this.sortKey,
    required this.descending,
    required this.onSort,
  });
  final FileColumns columns;
  final FileSortKey sortKey;
  final bool descending;
  final ValueChanged<FileSortKey> onSort;

  static double heightFor(TextScaler scaler) => math.max(26, scaler.scale(12) * 1.4 + 8);

  Widget _heading(BuildContext context, FileSortKey key, {bool end = false}) {
    final cs = Theme.of(context).colorScheme;
    final sorted = key == sortKey;
    final label = Flexible(
      child: Text(
        key.label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: sorted ? cs.foreground : null, fontWeight: sorted ? FontWeight.w600 : null),
      ),
    );
    final arrow = Icon(descending ? LucideIcons.chevronDown : LucideIcons.chevronUp, size: 12, color: cs.foreground);
    return PressableRow(
      label: sorted ? '${key.label}, sorted ${descending ? 'descending' : 'ascending'}' : '${key.label}, sort',
      borderRadius: BorderRadius.zero,
      onPressed: () => onSort(key),
      builder: (context, state) => SizedBox(
        height: double.infinity,
        child: Row(
          mainAxisAlignment: end ? MainAxisAlignment.end : MainAxisAlignment.start,
          children: [
            if (sorted && end) arrow,
            label,
            if (sorted && !end) ...[const SizedBox(width: 2), arrow],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget plain(String text) => Align(
      alignment: Alignment.centerLeft,
      child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
    return Container(
      height: heightFor(MediaQuery.textScalerOf(context)),
      padding: const EdgeInsets.symmetric(horizontal: Space.md),
      decoration: BoxDecoration(
        color: cs.card,
        border: Border(bottom: BorderSide(color: cs.border)),
      ),
      child: DefaultTextStyle.merge(
        style: TextStyle(fontSize: 12, color: cs.mutedForeground),
        child: Row(
          children: [
            Expanded(child: _heading(context, FileSortKey.name)),
            ...columns.cells(
              context,
              size: _heading(context, FileSortKey.size, end: true),
              modified: _heading(context, FileSortKey.modified),
              permissions: plain('Permissions'),
              owner: plain('Owner'),
            ),
          ],
        ),
      ),
    );
  }
}

/// One row of the desktop list: icon, name and the columns there is room for.
class FileRowCells extends StatelessWidget {
  const FileRowCells({super.key, required this.entry, required this.columns, this.measured});
  final FileEntry entry;
  final FileColumns columns;

  /// A folder's size, once the user had it calculated.
  final DirectorySizeResult? measured;

  /// A file's size; a folder's only once measured, and then marked as cached.
  Widget _size() {
    final e = entry;
    if (!e.isDirectory) {
      return Text(
        e.size == null ? '' : formatBytes(e.size!),
        textAlign: TextAlign.right,
        maxLines: 1,
        style: fileFigures,
      ).xSmall().muted();
    }
    final known = measured;
    if (known == null) return const SizedBox.shrink();
    final incomplete = known.status == DirectorySizeStatus.incomplete;
    return Tooltip(
      tooltip: (_) => TooltipContainer(
        child: Text(
          'Cached: measured ${formatRelative(known.startedAt)}${incomplete ? ', incomplete' : ''}. '
          'Calculate again for a current figure.',
        ),
      ),
      child: Text(
        '${incomplete ? '≥ ' : ''}${formatBytes(known.bytes)}',
        textAlign: TextAlign.right,
        maxLines: 1,
        style: fileFigures.copyWith(fontStyle: FontStyle.italic),
      ).xSmall().muted(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final e = entry;
    final mono = TextStyle(fontFamily: monoFont, fontSize: 12, color: cs.mutedForeground);
    return Row(
      children: [
        Icon(fileIcon(e), size: 14, color: fileIconColor(cs, e)),
        const SizedBox(width: Space.sm),
        Expanded(child: FileName(e)),
        ...columns.cells(
          context,
          size: _size(),
          modified: Text(
            e.modified == null ? '' : formatDateTime(e.modified!),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: fileFigures,
          ).xSmall().muted(),
          permissions: Text(fileModeText(e), maxLines: 1, style: mono),
          owner: Text(
            [e.owner, e.group].whereType<String>().map(printable).join(':'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: mono,
          ),
        ),
      ],
    );
  }
}
