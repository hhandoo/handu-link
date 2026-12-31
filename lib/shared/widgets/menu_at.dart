import 'package:shadcn_flutter/shadcn_flutter.dart';

/// Opens a right-click menu with [items] at [position] (global), as
/// [ContextMenu] does, for views that handle right-clicks themselves.
void showMenuAt(BuildContext context, Offset position, List<MenuItem> items) => showDropdown<void>(
  context: context,
  position: position + const Offset(8, 0),
  offset: Offset.zero,
  alignment: Alignment.topLeft,
  anchorAlignment: Alignment.topRight,
  follow: false,
  dismissBackdropFocus: false,
  builder: (_) => DropdownMenu(children: items),
);
