import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/platform/platform_info.dart';
import '../../../core/utilities/format.dart';
import '../../../domain/entities/entities.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/app_select.dart';
import '../../../shared/widgets/common.dart';
import '../transfer_conflict.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';

/// Asks what to do with [conflicts], items whose names are taken in
/// [place] ("on the server, in /srv/www"). Returns the choice for each, or
/// null when the user goes back.
Future<List<TransferConflictPolicy>?> askTransferConflicts(
  BuildContext context,
  List<TransferConflict> conflicts, {
  required String place,
  String backLabel = 'Cancel',
}) => showAppDialog<List<TransferConflictPolicy>>(
  context,
  (_) => TransferConflictDialog(conflicts: conflicts, place: place, backLabel: backLabel),
);

/// Asks about the files [task] is waiting with, and lets it go on.
Future<void> decideTransferConflicts(BuildContext context, TransferQueue queue, TransferTask task) async {
  final files = task.conflicts.toList();
  if (files.isEmpty) return;
  final up = task.isUpload;
  final choices = await askTransferConflicts(
    context,
    [
      for (final f in files)
        TransferConflict(
          name: printable(f.path.isEmpty ? task.name : f.path),
          incoming: FileVersion(
            size: f.size,
            modified: f.modified == null ? null : DateTime.fromMillisecondsSinceEpoch(f.modified! * 1000),
          ),
          load: () => queue.destinationOf(task, f),
        ),
    ],
    place: up ? 'on ${printable(task.server.label)}' : 'on $thisDevice',
    backLabel: 'Decide later',
  );
  if (choices != null) queue.decideConflicts(task, Map.fromIterables(files, choices));
}

/// "this computer" or "this phone".
String get thisDevice => PlatformInfo.isAndroid ? 'this phone' : 'this computer';

String _label(TransferConflictPolicy p, {required bool folder}) => switch (p) {
  TransferConflictPolicy.ask => 'Merge, ask about each file',
  TransferConflictPolicy.overwrite => folder ? 'Merge and replace files' : 'Replace',
  TransferConflictPolicy.newer => folder ? 'Merge, replace older files' : 'Replace if older',
  TransferConflictPolicy.resume => folder ? 'Merge, continue partial files' : 'Continue it',
  TransferConflictPolicy.rename => 'Keep both',
  TransferConflictPolicy.skip => 'Skip',
};

String _explain(TransferConflictPolicy p, {required bool folder}) => switch (p) {
  TransferConflictPolicy.ask => 'Adds what is missing, then asks about files that are there already.',
  TransferConflictPolicy.overwrite =>
    folder
        ? 'Files inside with the same name are replaced. Others stay.'
        : 'The new file takes the place of the one that is there.',
  TransferConflictPolicy.newer => 'Replaces only what is older than the new version, and leaves the rest alone.',
  TransferConflictPolicy.resume =>
    'Adds the missing rest, after checking that what is there is the beginning of the new file.',
  TransferConflictPolicy.rename => 'The new one gets a number after its name.',
  TransferConflictPolicy.skip => folder ? 'Nothing in the folder is copied.' : 'What is there stays as it is.',
};

class TransferConflictDialog extends StatefulWidget {
  const TransferConflictDialog({super.key, required this.conflicts, required this.place, this.backLabel = 'Cancel'});
  final List<TransferConflict> conflicts;
  final String place;
  final String backLabel;

  @override
  State<TransferConflictDialog> createState() => _TransferConflictDialogState();
}

class _TransferConflictDialogState extends State<TransferConflictDialog> {
  /// Nothing is chosen at first: replacing must never be one careless Enter
  /// away.
  TransferConflictPolicy? _all;
  final _single = <int, TransferConflictPolicy>{};
  final _asked = <int>{};

  List<TransferConflict> get _items => widget.conflicts;

  TransferConflictPolicy? _choice(int i) => _single[i] ?? _items[i].fit(_all);

  /// Looks up what is at the destination, for an item that is on screen.
  void _look(int i) {
    final item = _items[i];
    if (item.existing != null || item.load == null || !_asked.add(i)) return;
    item.load!().then((v) {
      if (mounted && v != null) setState(() => item.existing = v);
    });
  }

  void _submit() => Navigator.of(context).pop([for (var i = 0; i < _items.length; i++) _choice(i)!]);

  @override
  Widget build(BuildContext context) {
    final one = _items.length == 1;
    final undecided = [
      for (var i = 0; i < _items.length; i++)
        if (_choice(i) == null) i,
    ].length;
    final choice = one ? _choice(0) : null;
    final replaces = choice == TransferConflictPolicy.overwrite;
    return AppDialog(
      title: one ? '${_items.single.name} is there already' : '${plural(_items.length, 'item')} are there already',
      subtitle: widget.place.replaceRange(0, 1, widget.place[0].toUpperCase()),
      width: one ? 520 : 680,
      actions: [
        if (!one && _all != null && undecided > 0) Text('${formatCount(undecided)} still to decide').xSmall().muted(),
        OutlineButton(onPressed: () => Navigator.of(context).pop(), child: Text(widget.backLabel)),
        if (replaces && !_items.single.isDirectory)
          DestructiveButton(onPressed: _submit, child: const Text('Replace'))
        else
          PrimaryButton(onPressed: undecided == 0 ? _submit : null, child: const Text('Continue')),
      ],
      child: one ? _one(context) : _many(context),
    );
  }

  Widget _one(BuildContext context) {
    _look(0);
    final item = _items.single;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Versions(item: item),
        const SizedBox(height: Space.md),
        for (final p in item.choices)
          // With both dates in view, the user sees which is newer.
          if (item.isDirectory || p != TransferConflictPolicy.newer)
            _ChoiceRow(
              title: _label(p, folder: item.isDirectory),
              detail: _explain(p, folder: item.isDirectory),
              selected: _choice(0) == p,
              onSelect: () => setState(() => _single[0] = p),
            ),
      ],
    );
  }

  Widget _many(BuildContext context) {
    final folders = _items.every((c) => c.isDirectory);
    final offered = [
      for (final p in TransferConflictPolicy.values)
        if (_items.any((c) => c.choices.contains(p) || (p == TransferConflictPolicy.resume && c.load != null))) p,
    ];
    final height = MediaQuery.sizeOf(context).height;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LabeledField(
          label: 'For all of them',
          help: _all == null ? 'Each can still be changed below.' : _explain(_all!, folder: folders),
          child: AppSelect<TransferConflictPolicy>(
            value: _all,
            options: offered,
            placeholder: 'Choose what to do',
            label: (p) => _label(p, folder: folders || p == TransferConflictPolicy.ask),
            onChanged: (p) => setState(() {
              _all = p;
              // For all of them: single choices made before give way.
              _single.clear();
            }),
          ),
        ),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: (height * 0.42).clamp(140, 420)),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: Theme.of(context).colorScheme.border),
              borderRadius: BorderRadius.circular(Theme.of(context).radiusMd),
            ),
            child: ListView.builder(
              shrinkWrap: _items.length < 20,
              itemCount: _items.length,
              itemBuilder: (context, i) => _row(context, i),
            ),
          ),
        ),
      ],
    );
  }

  Widget _row(BuildContext context, int i) {
    _look(i);
    final item = _items[i];
    final cs = Theme.of(context).colorScheme;
    final select = Semantics(
      label: 'What to do with ${item.name}',
      child: AppSelect<TransferConflictPolicy>(
        value: _choice(i),
        options: item.choices,
        placeholder: 'Choose',
        label: (p) => _label(p, folder: item.isDirectory),
        onChanged: (p) => setState(() => p == null ? _single.remove(i) : _single[i] = p),
      ),
    );
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _Name(item: item),
        const SizedBox(height: Space.xs),
        _Versions(item: item, compact: true),
      ],
    );
    return Container(
      padding: const EdgeInsets.all(Space.md),
      decoration: BoxDecoration(
        border: i == _items.length - 1 ? null : Border(bottom: BorderSide(color: cs.border)),
      ),
      child: Layout.isPhone(context) || largeText(context)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                text,
                const SizedBox(height: Space.sm),
                select,
              ],
            )
          : Row(
              children: [
                Expanded(child: text),
                const SizedBox(width: Space.md),
                SizedBox(width: 230, child: select),
              ],
            ),
    );
  }
}

class _Name extends StatelessWidget {
  const _Name({required this.item});
  final TransferConflict item;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Icon(
        item.isDirectory ? LucideIcons.folder : LucideIcons.file,
        size: 14,
        color: Theme.of(context).colorScheme.mutedForeground,
        semanticLabel: item.isDirectory ? 'Folder' : 'File',
      ),
      const SizedBox(width: Space.sm),
      Expanded(child: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis).small().medium()),
    ],
  );
}

/// The two versions below each other: size, time, and which is newer.
class _Versions extends StatelessWidget {
  const _Versions({required this.item, this.compact = false});
  final TransferConflict item;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final there = item.existing;
    final mine = item.incoming.modified, theirs = there?.modified;
    // SFTP gives whole seconds, so less than that is no difference.
    final gap = mine == null || theirs == null ? 0 : mine.difference(theirs).inSeconds;
    final muted = TextStyle(fontSize: TypeScale.caption, color: cs.mutedForeground);

    Widget line(String which, FileVersion? v, {required bool newer}) {
      final size = v?.size;
      final facts = [
        if (item.isDirectory) 'Folder' else if (v == null) 'Not known' else if (size != null) formatBytes(size),
        if (v?.modified case final m?) formatDateTime(m),
      ];
      return Semantics(
        container: true,
        label: '$which: ${facts.join(', ')}${newer ? ', newer' : ''}',
        excludeSemantics: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: Row(
            children: [
              SizedBox(
                width: MediaQuery.textScalerOf(context).scale(60),
                child: Text(which, style: muted),
              ),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: facts.join('   ')),
                      if (newer)
                        TextSpan(
                          text: '   newer',
                          style: TextStyle(
                            color: StatusColors.text(StatusColors.success, Theme.of(context).brightness),
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                    ],
                  ),
                  maxLines: compact ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: muted.copyWith(color: cs.foreground, fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final lines = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        line('New', item.incoming, newer: gap > 0),
        line('Existing', there, newer: gap < 0),
        if (item.differsInKind)
          Padding(
            padding: const EdgeInsets.only(top: Space.xs),
            child: Text(
              item.isDirectory
                  ? 'A file has this name there, which a folder cannot replace.'
                  : 'A folder has this name there, which a file cannot replace.',
              style: muted,
            ),
          ),
      ],
    );
    if (compact) return lines;
    return Container(
      padding: const EdgeInsets.all(Space.md),
      decoration: BoxDecoration(
        color: cs.muted.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(Theme.of(context).radiusMd),
      ),
      child: lines,
    );
  }
}

/// One of several choices, with what it does.
class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({required this.title, required this.detail, required this.selected, required this.onSelect});
  final String title;
  final String detail;
  final bool selected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return MergeSemantics(
      child: Semantics(
        inMutuallyExclusiveGroup: true,
        checked: selected,
        child: PressableRow(
          label: '$title. $detail',
          onPressed: onSelect,
          builder: (context, state) => Container(
            constraints: BoxConstraints(minHeight: Layout.isTouch(context) ? Targets.minTouch : 0),
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
            decoration: BoxDecoration(
              color: selected || state.highlight ? cs.muted.withValues(alpha: selected ? 1 : 0.5) : null,
              borderRadius: BorderRadius.circular(theme.radiusMd),
            ),
            child: Row(
              children: [
                Icon(
                  selected ? LucideIcons.circleDot : LucideIcons.circle,
                  size: 16,
                  color: selected ? AppTheme.accentText(context) : cs.mutedForeground,
                ),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [Text(title).small().medium(), Text(detail).xSmall().muted()],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
