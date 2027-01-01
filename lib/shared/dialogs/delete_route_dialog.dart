import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../app/theme/app_theme.dart';
import '../../domain/entities/entities.dart';
import '../widgets/common.dart';
import '../widgets/app_select.dart';
import 'app_dialogs.dart';

/// Where the users of a deleted proxy or jump host go: [id], or directly to
/// their servers (null).
class RouteReplacement {
  const RouteReplacement(this.id);
  final String? id;
}

/// Asks where the records that use a proxy or jump host should go before it
/// is deleted: through another one, or, only when chosen, directly.
class DeleteRouteDialog extends StatefulWidget {
  const DeleteRouteDialog({
    super.key,
    required this.title,
    required this.confirmLabel,
    required this.usage,
    required this.others,
    required this.directLabel,
    required this.directHelp,
    this.note,
  });

  final String title;
  final String confirmLabel;
  final RouteUsage usage;

  /// What can take its place: id to label.
  final Map<String, String> others;
  final String directLabel;
  final String directHelp;

  /// What else the deletion does or leaves.
  final String? note;

  @override
  State<DeleteRouteDialog> createState() => _DeleteRouteDialogState();
}

class _DeleteRouteDialogState extends State<DeleteRouteDialog> {
  /// Nothing is chosen at first: the user must pick.
  static const _direct = '\u0000direct';
  String? _choice;

  @override
  Widget build(BuildContext context) {
    final users = [
      ...widget.usage.connections.map((n) => 'SSH connection "$n"'),
      ...widget.usage.sftpServers.map((n) => 'SFTP server "$n"'),
      ...widget.usage.groups.map((n) => 'group "$n"'),
    ];
    return AppDialog(
      title: widget.title,
      icon: LucideIcons.trash2,
      actions: [
        OutlineButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        DestructiveButton(
          onPressed: _choice == null
              ? null
              : () => Navigator.of(context).pop(RouteReplacement(_choice == _direct ? null : _choice)),
          child: Text(widget.confirmLabel),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Used by ${users.take(8).join(', ')}${users.length > 8 ? ' and ${users.length - 8} more' : ''}.')
              .small(),
          const SizedBox(height: Space.md),
          LabeledField(
            label: 'Move them to',
            help: _choice == _direct ? widget.directHelp : null,
            child: AppSelect<String>(
              value: _choice,
              placeholder: 'Choose…',
              options: [...widget.others.keys, _direct],
              label: (id) => id == _direct ? widget.directLabel : widget.others[id] ?? id,
              onChanged: (v) => setState(() => _choice = v),
            ),
          ),
          if (widget.note case final note?) ...[const SizedBox(height: Space.sm), Text(note).xSmall().muted()],
        ],
      ),
    );
  }
}
