import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/responsive.dart';
import '../file_source.dart';

/// The permissions chosen for a selection.
class PermissionsChoice {
  const PermissionsChoice({required this.files, required this.folders, required this.recursive});
  final int files;
  final int folders;
  final bool recursive;
}

/// Asks for new permissions for [entries], links already left out unless
/// the one entry is a link: then [linkTarget] is what it points to and what
/// is changed.
Future<PermissionsChoice?> showPermissionsDialog(
  BuildContext context,
  List<FileEntry> entries, {
  FileEntry? linkTarget,
  int skippedLinks = 0,
}) => showAppDialog<PermissionsChoice>(
  context,
  (_) => _PermissionsDialog(entries: entries, linkTarget: linkTarget, skippedLinks: skippedLinks),
);

class _PermissionsDialog extends StatefulWidget {
  const _PermissionsDialog({required this.entries, required this.linkTarget, required this.skippedLinks});
  final List<FileEntry> entries;
  final FileEntry? linkTarget;
  final int skippedLinks;

  @override
  State<_PermissionsDialog> createState() => _PermissionsDialogState();
}

class _PermissionsDialogState extends State<_PermissionsDialog> {
  /// What is changed: the link's target in place of the link.
  late final List<FileEntry> _items = widget.linkTarget == null ? widget.entries : [widget.linkTarget!];
  late final List<FileEntry> _folderItems = _items.where((e) => e.isDirectory).toList();
  late final List<FileEntry> _fileItems = _items.where((e) => !e.isDirectory).toList();
  late final bool _mixed = [_folderItems, _fileItems].any((l) => l.map((e) => e.mode).toSet().length > 1);
  bool _recursive = false;

  late int? _folders = _folderItems.firstOrNull?.mode ?? 0x1ED;

  /// Taken from the folders when there is no file to take it from: without
  /// "execute", which lets people into a folder and would make every file a
  /// program.
  late int? _files = _fileItems.isEmpty ? _fileModeFor(_folders!) : _fileItems.first.mode ?? 0x1A4;

  static int _fileModeFor(int folder) => folder & 0x1B6;

  bool get _showFolders => _folderItems.isNotEmpty;
  bool get _showFiles => _fileItems.isNotEmpty || _recursive;
  bool get _valid => (!_showFolders || _folders != null) && (!_showFiles || _files != null);

  void _apply() =>
      Navigator.of(context)
          .pop(PermissionsChoice(files: _files ?? 0x1A4, folders: _folders ?? 0x1ED, recursive: _recursive));

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    final target = widget.linkTarget;
    final both = _showFolders && _showFiles;
    return AppDialog(
      title: 'Permissions for ${entries.length == 1 ? printable(entries.first.name) : plural(entries.length, 'item')}',
      icon: LucideIcons.lock,
      width: 460,
      actions: [
        OutlineButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        PrimaryButton(onPressed: _valid ? _apply : null, child: const Text('Apply')),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (target != null)
            Padding(
              padding: const EdgeInsets.only(bottom: Space.md),
              child: NoticePanel(
                tone: NoticeTone.warning,
                message: 'This is a link. What it points to is changed.',
                hint: entries.first.linkTarget == null ? null : printable(entries.first.linkTarget!),
              ),
            ),
          if (widget.skippedLinks > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: Space.md),
              child: NoticePanel(
                message: widget.skippedLinks == 1
                    ? '1 link is left alone.'
                    : '${widget.skippedLinks} links are left alone.',
              ),
            ),
          if (_mixed)
            Padding(
              padding: const EdgeInsets.only(bottom: Space.md),
              child: const Text('They have different permissions now. All of them get the ones below.').small().muted(),
            ),
          if (_showFolders) ...[
            if (both) const SectionLabel('Folders', padding: EdgeInsets.only(bottom: Space.sm)),
            ModeEditor(
              key: const ValueKey('folders'),
              label: both ? 'Folders' : '',
              mode: _folders ?? 0x1ED,
              onChanged: (m) => setState(() => _folders = m),
            ),
          ],
          if (_showFiles) ...[
            if (both) const SectionLabel('Files', padding: EdgeInsets.only(bottom: Space.sm)),
            ModeEditor(
              key: const ValueKey('files'),
              label: both ? 'Files' : '',
              mode: _files ?? 0x1A4,
              onChanged: (m) => setState(() => _files = m),
            ),
          ],
          if (_showFolders && target == null) ...[
            ToggleSemantics(
              child: Checkbox(
                state: _recursive ? CheckboxState.checked : CheckboxState.unchecked,
                trailing: Flexible(child: const Text('Also change everything inside the folders').small()),
                onChanged: (s) => setState(() {
                  _recursive = s == CheckboxState.checked;
                  if (_recursive && _fileItems.isEmpty) _files = _fileModeFor(_folders ?? 0x1ED);
                }),
              ),
            ),
            const SizedBox(height: Space.xs),
            const Text('Links inside are not followed or changed.').xSmall().muted(),
          ],
        ],
      ),
    );
  }
}

/// A file mode as checkboxes and as an octal number, each following the
/// other. Reports null while the number is not a mode.
class ModeEditor extends StatefulWidget {
  const ModeEditor({super.key, required this.mode, required this.onChanged, this.label = ''});

  /// Where it starts; later changes are its own.
  final int mode;
  final ValueChanged<int?> onChanged;

  /// Said before each checkbox when there are two editors: "Files".
  final String label;

  @override
  State<ModeEditor> createState() => _ModeEditorState();
}

class _ModeEditorState extends State<ModeEditor> {
  late int _mode = widget.mode;
  late final _octal = TextEditingController(text: formatOctal(widget.mode));
  bool _valid = true;

  @override
  void dispose() {
    _octal.dispose();
    super.dispose();
  }

  void _toggle(int bit) {
    setState(() {
      _mode ^= bit;
      _valid = true;
      _octal.text = formatOctal(_mode);
    });
    widget.onChanged(_mode);
  }

  void _typed(String text) {
    final t = text.trim();
    final mode = RegExp(r'^[0-7]{3,4}$').hasMatch(t) ? int.parse(t, radix: 8) : null;
    setState(() {
      _valid = mode != null;
      if (mode != null) _mode = mode;
    });
    widget.onChanged(mode);
  }

  Widget _box(String name, int bit, {Widget? trailing}) => ToggleSemantics(
    label: trailing == null ? '${widget.label.isEmpty ? '' : '${widget.label}, '}$name' : null,
    child: Checkbox(
      state: _mode & bit != 0 ? CheckboxState.checked : CheckboxState.unchecked,
      trailing: trailing,
      onChanged: (_) => _toggle(bit),
    ),
  );

  @override
  Widget build(BuildContext context) {
    const who = ['Owner', 'Group', 'Others'];
    const what = ['Read', 'Write', 'Execute'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ExcludeSemantics(
          child: Row(
            children: [
              const Expanded(child: SizedBox.shrink()),
              for (final w in what)
                Expanded(child: Text(w, maxLines: 1, overflow: TextOverflow.ellipsis).xSmall().muted()),
            ],
          ),
        ),
        for (final (row, name) in who.indexed)
          ConstrainedBox(
            constraints: BoxConstraints(minHeight: Layout.isTouch(context) ? Targets.minTouch : 30),
            child: Row(
              children: [
                Expanded(child: ExcludeSemantics(child: Text(name).small())),
                for (final (col, w) in what.indexed)
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _box('$name, ${w.toLowerCase()}', 1 << (8 - row * 3 - col)),
                    ),
                  ),
              ],
            ),
          ),
        const SizedBox(height: Space.sm),
        Wrap(
          spacing: Space.lg,
          runSpacing: Space.sm,
          children: [
            _box('setuid', 0x800, trailing: Flexible(child: const Text('Run as owner (setuid)').small())),
            _box('setgid', 0x400, trailing: Flexible(child: const Text('Keep group (setgid)').small())),
            _box('sticky', 0x200, trailing: Flexible(child: const Text('Only owners delete (sticky)').small())),
          ],
        ),
        const SizedBox(height: Space.md),
        LabeledField(
          label: '${widget.label.isEmpty ? '' : '${widget.label}: '}Octal mode',
          help: 'For example 644, 755, or 2775 with setgid.',
          error: _valid ? null : 'Enter three or four digits from 0 to 7.',
          trailing: ExcludeSemantics(
            child: Text(formatPermissions(_mode), style: const TextStyle(fontFamily: monoFont, fontSize: 12)),
          ),
          child: TextField(controller: _octal, onChanged: _typed),
        ),
      ],
    );
  }
}

/// The owner and group chosen; null leaves one as it is.
class OwnerChoice {
  const OwnerChoice({required this.uid, required this.gid, required this.recursive});
  final int? uid;
  final int? gid;
  final bool recursive;
}

/// Asks for a new owner and group, as numbers: SFTP has no names.
Future<OwnerChoice?> showOwnerDialog(
  BuildContext context,
  List<FileEntry> entries, {
  FileEntry? linkTarget,
  int skippedLinks = 0,
}) => showAppDialog<OwnerChoice>(
  context,
  (_) => _OwnerDialog(entries: entries, linkTarget: linkTarget, skippedLinks: skippedLinks),
);

class _OwnerDialog extends StatefulWidget {
  const _OwnerDialog({required this.entries, required this.linkTarget, required this.skippedLinks});
  final List<FileEntry> entries;
  final FileEntry? linkTarget;
  final int skippedLinks;

  @override
  State<_OwnerDialog> createState() => _OwnerDialogState();
}

class _OwnerDialogState extends State<_OwnerDialog> {
  late final List<FileEntry> _of = widget.linkTarget == null ? widget.entries : [widget.linkTarget!];
  late final _uid = TextEditingController(text: _common((e) => e.uid));
  late final _gid = TextEditingController(text: _common((e) => e.gid));
  bool _recursive = false;

  /// The number all items share, or empty when they differ.
  String _common(int? Function(FileEntry) of) {
    final all = _of.map(of).toSet();
    return all.length == 1 && all.single != null ? '${all.single}' : '';
  }

  @override
  void dispose() {
    _uid.dispose();
    _gid.dispose();
    super.dispose();
  }

  static String? _error(String text) {
    final t = text.trim();
    if (t.isEmpty) return null;
    final n = RegExp(r'^\d{1,10}$').hasMatch(t) ? int.parse(t) : null;
    // The largest one is no id: chown takes it to mean "leave as it is".
    return n == null || n >= 0xFFFFFFFF ? 'Enter a number, such as 1000.' : null;
  }

  static int? _id(TextEditingController c) => int.tryParse(c.text.trim());

  @override
  Widget build(BuildContext context) {
    final uidError = _error(_uid.text);
    final gidError = _error(_gid.text);
    final valid = uidError == null && gidError == null && (_id(_uid) != null || _id(_gid) != null);
    final names = _of.length == 1 ? _of.single : null;
    String now(String? name, int? id) => name == null || name == '$id' ? '' : ' Now $name.';
    return AppDialog(
      title:
          'Owner of ${widget.entries.length == 1 ? printable(widget.entries.first.name) : plural(_of.length, 'item')}',
      icon: LucideIcons.userCog,
      width: 460,
      actions: [
        OutlineButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        PrimaryButton(
          onPressed: valid
              ? () => Navigator.of(context).pop(OwnerChoice(uid: _id(_uid), gid: _id(_gid), recursive: _recursive))
              : null,
          child: const Text('Apply'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.linkTarget != null)
            const Padding(
              padding: EdgeInsets.only(bottom: Space.md),
              child: NoticePanel(tone: NoticeTone.warning, message: 'This is a link. What it points to is changed.'),
            ),
          if (widget.skippedLinks > 0)
            Padding(
              padding: const EdgeInsets.only(bottom: Space.md),
              child: NoticePanel(
                message: widget.skippedLinks == 1
                    ? '1 link is left alone.'
                    : '${widget.skippedLinks} links are left alone.',
              ),
            ),
          FieldRow(
            children: [
              LabeledField(
                label: 'User ID',
                error: uidError,
                help: 'Empty leaves it as it is.${now(names?.owner, names?.uid)}',
                child: TextField(controller: _uid, onChanged: (_) => setState(() {})),
              ),
              LabeledField(
                label: 'Group ID',
                error: gidError,
                help: 'Empty leaves it as it is.${now(names?.group, names?.gid)}',
                child: TextField(controller: _gid, onChanged: (_) => setState(() {})),
              ),
            ],
          ),
          const Text(
            'SFTP takes numbers, not names. Most servers let only root change the owner, and the setuid and setgid '
            'bits may be cleared.',
          ).xSmall().muted(),
          if (widget.linkTarget == null && widget.entries.any((e) => e.isDirectory)) ...[
            const SizedBox(height: Space.md),
            ToggleSemantics(
              child: Checkbox(
                state: _recursive ? CheckboxState.checked : CheckboxState.unchecked,
                trailing: Flexible(child: const Text('Also change everything inside the folders').small()),
                onChanged: (s) => setState(() => _recursive = s == CheckboxState.checked),
              ),
            ),
            const SizedBox(height: Space.xs),
            const Text('Links inside are not followed or changed.').xSmall().muted(),
          ],
        ],
      ),
    );
  }
}
