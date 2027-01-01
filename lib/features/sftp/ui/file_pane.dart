import 'dart:async';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart' show SftpAbortError;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/gestures.dart' show kBackMouseButton, kDoubleTapTimeout, kForwardMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/platform/android_bridge.dart';
import '../../../core/security/shell.dart';
import '../../../core/utilities/format.dart';
import '../../../domain/entities/app_settings.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/files/user_files.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/responsive.dart';
import '../../settings/app_lock.dart';
import '../directory_size.dart';
import '../file_operations.dart';
import '../file_sort.dart';
import '../file_source.dart';
import '../text_content.dart';
import 'directory_size_panel.dart';
import 'file_operation_bar.dart';
import 'file_preview_dialog.dart';
import 'file_rows.dart';
import 'file_search_dialog.dart';
import 'path_bar.dart';
import 'text_editor_dialog.dart';
import 'permissions_dialog.dart';
import 'transfer_conflicts.dart' show thisDevice;

export 'file_rows.dart' show fileRowSelectedTint;

/// Payload for drags between the two panes.
class FileDragData {
  const FileDragData({required this.remote, required this.entries});
  final bool remote;
  final List<FileEntry> entries;
}

/// Where a pane was left, what it showed there, and the folders Back and
/// Forward go to.
typedef _Visit = ({String dir, List<FileEntry> entries, List<String> back, List<String> forward});

/// How a folder came to be opened: what it does to Back and Forward.
enum _Way { open, back, forward }

/// The last visit of each local start folder, and of each server while it
/// stays connected (a new connection starts afresh). Going to another page
/// and back opens the pane where it was, its listing shown at once while it
/// is read again.
final _localVisits = <String, _Visit>{};
final _remoteVisits = Expando<_Visit>('file pane visit');

_Visit? _lastVisit(FileSource src) => src is LocalFileSource ? _localVisits[src.startPath] : _remoteVisits[src];

void _keepVisit(FileSource src, _Visit visit) {
  if (src is LocalFileSource) {
    _localVisits[src.startPath] = visit;
  } else {
    _remoteVisits[src] = visit;
  }
}

/// A browsable file list with path bar, selection, context menu and
/// drag-and-drop. Transfers are delegated to [onTransfer].
class FilePane extends ConsumerStatefulWidget {
  const FilePane({
    super.key,
    required this.title,
    this.titleDetail,
    this.whenNotConnected,
    required this.source,
    required this.onTransfer,
    this.onReceive,
    this.onOsDrop,
    this.transferLabel,
    this.refreshToken = 0,
    this.initialShowHidden = false,
    this.onShowHiddenChanged,
    this.onOpenTerminal,
    this.onCompareFile,
  });

  /// Whether hidden files show when a new source is opened.
  final bool initialShowHidden;

  /// Called when the user shows or hides them, to remember the choice.
  final ValueChanged<bool>? onShowHiddenChanged;

  /// Opens a terminal in a folder of this source; null where there is none.
  final Future<void> Function(String dir)? onOpenTerminal;

  /// Compares a file with one in the other pane; null where there is none.
  final Future<void> Function(FileEntry entry)? onCompareFile;

  /// "Local" or "Remote".
  final String title;

  /// What the side is, when known: the connection's name on the remote side.
  final String? titleDetail;

  /// What to do without a [source], when that is not choosing a server.
  final String? whenNotConnected;
  final FileSource? source;

  /// Sends [entries] to the other pane. [targetDir] is null when invoked
  /// from a menu (use the other pane's current folder).
  final Future<void> Function(List<FileEntry> entries) onTransfer;

  /// Entries dragged here from the other pane. [onTransfer] moves this pane's
  /// own entries away; this one moves the other pane's entries in, so the two
  /// go in opposite directions.
  final Future<void> Function(List<FileEntry> entries)? onReceive;

  /// Files dropped from the operating system (remote pane only).
  final Future<void> Function(List<String> paths, String targetDir)? onOsDrop;
  final String? transferLabel;

  /// Bump to force a reload (after transfers complete).
  final int refreshToken;

  @override
  ConsumerState<FilePane> createState() => FilePaneState();
}

class FilePaneState extends ConsumerState<FilePane> {
  String? _dir;
  List<FileEntry> _entries = const [];
  final _selected = <String>{};

  /// The keyboard's place in the list, and where a range started with Shift
  /// goes from. Paths, not row numbers: the rows move as files come and go.
  String? _cursor;
  String? _anchor;
  bool _loading = false;
  int _loads = 0;

  /// The folder the latest read is for, until it answers.
  String? _opening;
  AppException? _error;

  /// The folder [_error] is about, for trying again.
  String? _failed;
  List<String> _back = [];
  List<String> _forward = [];
  late bool _showHidden = widget.initialShowHidden;
  late FileSortKey _sortKey;
  late bool _descending;

  /// The filter while its bar is open: part of a name.
  bool _filtering = false;
  final _filter = TextEditingController();
  final _filterFocus = FocusNode(debugLabel: 'file-filter');
  List<FileEntry>? _shown;
  bool _editingPath = false;
  bool _dropHover = false;
  final _focus = FocusNode(debugLabel: 'file-pane');
  final _scroll = ScrollController();
  double _rowHeight = 26;

  /// The size calculation shown at the bottom of the pane: running, or a
  /// result kept until the user dismisses it.
  DirectorySizeResult? _size;
  SizeCancellation? _sizeCancel;

  String? get currentDir => _dir;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
    final settings = ref.read(settingsProvider);
    _sortKey = settings.fileSortKey;
    _descending = settings.fileSortDescending;
    _init();
  }

  /// Redraws the keyboard cursor when the list gains or loses focus.
  void _focusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(FilePane oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    if (old.source != widget.source) {
      _cancelSize(dismiss: true);
      _showHidden = widget.initialShowHidden;
      _dir = null;
      _opening = null;
      _error = null;
      _failed = null;
      _loading = false;
      _back = [];
      _forward = [];
      _setEntries(const []);
      _selected.clear();
      _cursor = _anchor = null;
      _editingPath = false;
      _closeFilter();
      _init();
    } else if (old.refreshToken != widget.refreshToken) {
      refresh();
    }
  }

  @override
  void dispose() {
    _sizeCancel?.cancel();
    _filter.dispose();
    _filterFocus.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _setEntries(List<FileEntry> entries) {
    _entries = entries;
    _shown = null;
  }

  /// Opens the folder the pane was left in, or else the start folder.
  Future<void> _init() async {
    final src = widget.source;
    if (src == null) return;
    // One with problems stays on show; of another, only what was left undone
    // is worth saying.
    final done = ref.read(fileOperationsProvider)[src.cacheId];
    if (done != null && !done.running && done.failed == 0) {
      // Not while the page is being built.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _report(done);
        ref.read(fileOperationsProvider.notifier).dismiss(src);
      });
    }
    final last = _lastVisit(src);
    if (last != null) {
      setState(() {
        _dir = last.dir;
        _back = [...last.back];
        _forward = [...last.forward];
        _setEntries(last.entries);
      });
      final load = _loads + 1;
      await _load(last.dir, keepSelection: true);
      // Gone meanwhile (or unreadable now): the start folder instead, unless
      // the user has opened another folder since.
      if (!mounted || src != widget.source || _error == null || _loads != load) return;
    }
    await _goHome();
  }

  Future<void> _goHome() async {
    final src = widget.source;
    if (src == null) return;
    String? start;
    try {
      start = await src.home();
      if (!mounted || src != widget.source) return;
      if (await _load(start)) return;
    } on Object catch (e) {
      if (mounted && src == widget.source) setState(() => _error = AppException.from(e));
    }
    // The start folder saved with the server is gone or closed: without
    // another one the pane would have nowhere to go.
    if (!mounted || src != widget.source || _error == null) return;
    final load = _loads;
    final error = _error;
    try {
      final home = await src.userHome();
      if (!mounted || src != widget.source || load != _loads || home == start) return;
      if (await _load(home) && mounted) {
        showInfo(context, 'The start folder could not be opened, so your home folder is shown.');
      }
    } on Object {
      if (mounted && load == _loads) setState(() => _error = error);
    }
  }

  /// Reads [dir] and shows it; returns whether it is on show. [select] is
  /// selected and scrolled to when it is there.
  Future<bool> _load(String dir, {bool keepSelection = false, String? select, _Way way = _Way.open}) async {
    final src = widget.source;
    if (src == null || !mounted) return false;
    // Only the latest read is shown: a slow refresh of the old folder must
    // not replace the folder the user has since opened.
    final load = ++_loads;
    _opening = dir;
    setState(() {
      _loading = true;
      _error = null;
      _failed = null;
    });
    bool latest() => mounted && src == widget.source && load == _loads;
    try {
      final entries = _withKnownLinks(await src.list(dir));
      if (!latest()) return false;
      setState(() {
        if (dir != _dir) {
          _remember(dir, way);
          _closeFilter();
        }
        _dir = dir;
        _setEntries(entries);
        if (!keepSelection) {
          _selected.clear();
          _cursor = _anchor = null;
        } else {
          final paths = {for (final e in entries) e.path};
          _selected.retainAll(paths);
          if (!paths.contains(_cursor)) _cursor = null;
          if (!paths.contains(_anchor)) _anchor = null;
        }
        if (select != null && entries.any((e) => e.path == select)) {
          _selected
            ..clear()
            ..add(select);
          _cursor = _anchor = select;
        }
      });
      _keepVisit(src, (dir: dir, entries: entries, back: _back, forward: _forward));
      if (select != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCursor());
      } else if (!keepSelection && _scroll.hasClients) {
        _scroll.jumpTo(0);
      }
      unawaited(_describeLinks(src, dir, load));
      return true;
    } on Object catch (e) {
      if (latest()) {
        setState(() {
          _error = _explained(AppException.from(e));
          _failed = dir;
          // Not offered again: Back would lead nowhere each time.
          if (way == _Way.back) _back.remove(dir);
          if (way == _Way.forward) _forward.remove(dir);
        });
      }
      return false;
    } finally {
      if (load == _loads) {
        _opening = null;
        if (mounted) setState(() => _loading = false);
      }
    }
  }

  /// A closed SFTP channel does not come back by trying again.
  static AppException _explained(AppException e) => e.hint == null && e.cause is SftpAbortError
      ? AppException(e.kind, e.message, cause: e.cause, hint: 'Disconnect and connect again to go on.')
      : e;

  /// Notes the folder being left for Back or Forward.
  void _remember(String dir, _Way way) {
    final from = _dir;
    if (from == null) return;
    switch (way) {
      case _Way.open:
        _back = [..._back.skip(math.max(0, _back.length - 99)), from];
        _forward = [];
      case _Way.back:
        _back = _back.sublist(0, math.max(0, _back.lastIndexOf(dir)));
        _forward = [..._forward, from];
      case _Way.forward:
        _forward = _forward.sublist(0, math.max(0, _forward.lastIndexOf(dir)));
        _back = [..._back, from];
    }
  }

  /// [entries] with the link targets already known, so that reading the
  /// folder again does not make them blink.
  List<FileEntry> _withKnownLinks(List<FileEntry> entries) {
    final known = {
      for (final e in _entries)
        if (e.isSymlink && (e.linkTarget != null || e.isBroken)) e.path: e,
    };
    if (known.isEmpty) return entries;
    return [
      for (final e in entries)
        if (e.isSymlink && e.linkTarget == null && known[e.path] != null)
          e.withLink(target: known[e.path]!.linkTarget, broken: known[e.path]!.isBroken)
        else
          e,
    ];
  }

  /// Fills in where links point, after the folder is on show: over SFTP it
  /// takes more round trips than the listing itself.
  Future<void> _describeLinks(FileSource src, String dir, int load) async {
    final links = _entries.where((e) => e.isSymlink).toList();
    if (links.isEmpty) return;
    try {
      final described = {for (final e in await src.describeLinks(links)) e.path: e};
      if (!mounted || src != widget.source || load != _loads) return;
      setState(() => _setEntries([for (final e in _entries) described[e.path] ?? e]));
      _keepVisit(src, (dir: dir, entries: _entries, back: _back, forward: _forward));
    } on Object {
      // The links are listed all the same, only without their targets.
    }
  }

  /// Reads the folder again; while another folder is opening, that one, so
  /// a refresh never takes the user back to the folder they were leaving.
  void refresh() {
    final dir = _opening ?? _dir;
    if (dir != null) unawaited(_load(dir, keepSelection: dir == _dir));
  }

  /// The entries in the list, filtered and in order.
  List<FileEntry> get _visible {
    final filter = _filter.text.trim().toLowerCase();
    return _shown ??= sortEntries(
      _entries.where((e) => (_showHidden || !e.isHidden) && (filter.isEmpty || e.name.toLowerCase().contains(filter))),
      _sortKey,
      descending: _descending,
    );
  }

  /// The selected entries that are on show: hidden and filtered-out files
  /// are never acted on.
  List<FileEntry> get selection => _visible.where((e) => _selected.contains(e.path)).toList();

  void _setShowHidden(bool show) {
    setState(() {
      _showHidden = show;
      _shown = null;
    });
    widget.onShowHiddenChanged?.call(show);
  }

  /// Sorts by [key], or the other way round when it is sorted so already.
  void _sort(FileSortKey key, {bool? descending}) {
    setState(() {
      _descending = descending ?? (key == _sortKey && !_descending);
      _sortKey = key;
      _shown = null;
    });
    unawaited(
      ref
          .read(settingsProvider.notifier)
          .update((s) => s.copyWith(fileSortKey: _sortKey, fileSortDescending: _descending)),
    );
  }

  void _openFilter() {
    setState(() => _filtering = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _filterFocus.requestFocus();
    });
  }

  void _closeFilter() {
    _filtering = false;
    _filter.clear();
    _shown = null;
  }

  Future<void> _search() async {
    final src = widget.source;
    final dir = _dir;
    if (src == null || dir == null) return;
    final hit = await showFileSearch(context, src, dir, shownDir: _shownPath(dir));
    if (hit == null || !mounted || src != widget.source) return;
    if (hit.entry.name.startsWith('.') && !_showHidden) _setShowHidden(true);
    setState(_closeFilter);
    await _load(hit.dir, select: hit.path);
  }

  /// Opens a path the user typed.
  Future<void> _openTyped(String typed) async {
    final src = widget.source;
    if (src == null) return;
    setState(() => _editingPath = false);
    if (typed.trim().isEmpty) return;
    final dir = await guarded(context, () => resolveTypedPath(src, _dir, typed));
    if (dir != null && mounted && src == widget.source) await _load(dir);
  }

  void _editPath() {
    if (widget.source != null && widget.source!.root == null) setState(() => _editingPath = true);
  }

  void _goBack() {
    if (_back.isNotEmpty) unawaited(_load(_back.last, way: _Way.back, select: _dir));
  }

  void _goForward() {
    if (_forward.isNotEmpty) unawaited(_load(_forward.last, way: _Way.forward));
  }

  void _up() {
    final src = widget.source;
    final dir = _dir;
    if (src == null || dir == null || dir == src.root) return;
    final parent = src.pathContext.dirname(dir);
    // The folder just left is selected, to go on from there.
    if (parent != dir) unawaited(_load(parent, select: dir));
  }

  /// The folder as shown to the user: without the internal path on Android.
  String _shownPath(String dir) {
    final src = widget.source;
    if (src?.root == null) return dir;
    return src!.pathContext.joinAll(pathCrumbs(src, dir).map((c) => c.name));
  }

  /// With a finger there is no Ctrl or double-click: a tap opens a folder
  /// and adds a file to the selection or takes it out again.
  void _touchTap(FileEntry e) {
    // The list takes the keyboard, so a connected keyboard acts on it.
    _focus.requestFocus();
    // Counted as shown: the filter may hide what is selected.
    if (e.isDirectory && selection.isEmpty) return _open(e);
    _toggle(e);
  }

  void _toggle(FileEntry e) => setState(() {
    if (!_selected.remove(e.path)) _selected.add(e.path);
  });

  /// Copies files from elsewhere on the phone into this folder.
  Future<void> _addFiles() async {
    final dir = _dir;
    if (dir == null) return;
    await guarded(context, () async {
      final count = await copyPickedFilesTo(dir);
      if (count > 0 && mounted) showSuccess(context, '${plural(count, 'file')} added');
    });
    refresh();
  }

  Future<void> _saveToPhone(List<FileEntry> entries) async {
    for (final e in entries.where((e) => !e.isDirectory)) {
      final saved = await guarded(context, () => AndroidBridge.saveToPhone(e.path), errorTitle: 'Could not save');
      if (saved != true || !mounted) return;
      showSuccess(context, 'Saved ${e.name}');
    }
  }

  void _open(FileEntry e) {
    if (e.isDirectory) unawaited(_load(e.path));
  }

  bool _canPreview(FileEntry e) => !e.isDirectory && !e.isSpecial && !e.isBroken;

  void _preview(FileEntry e) {
    final src = widget.source;
    if (src != null && _canPreview(e)) unawaited(showFilePreview(context, src, e));
  }

  (String path, DateTime at)? _clicked;

  /// Two quick clicks open a folder or transfer a file. Told apart here, not
  /// by a double-tap recogniser: that holds every click back until no second
  /// one can follow, and misses two that arrive together on a busy machine.
  void _click(FileEntry e) {
    final keyboard = HardwareKeyboard.instance;
    final now = DateTime.now();
    final first = _clicked;
    _clicked = null;
    if (keyboard.isShiftPressed || keyboard.isControlPressed || keyboard.isMetaPressed) return _tap(e);
    if (first != null && first.$1 == e.path && now.difference(first.$2) < kDoubleTapTimeout) {
      e.isDirectory ? _open(e) : widget.onTransfer([e]);
      return;
    }
    _clicked = (e.path, now);
    _tap(e);
  }

  /// Whether editing is offered: larger files are only shown. The size of a
  /// link is not that of its target, so a link may turn out to be too large.
  bool _canEdit(FileEntry e) => _canPreview(e) && (e.isSymlink || (e.size ?? 0) <= TextContent.maxBytes);

  Future<void> _edit(FileEntry e) async {
    final src = widget.source;
    if (src == null || !_canPreview(e)) return;
    final saved = await showTextEditor(context, src, e, where: widget.titleDetail);
    if (!mounted) return;
    if (saved) refresh();
    // The keyboard goes on where it was in the list.
    _focus.requestFocus();
  }

  void _tap(FileEntry e) {
    final keyboard = HardwareKeyboard.instance;
    setState(() {
      if (keyboard.isShiftPressed && _anchor != null) {
        _selectRange(e.path);
      } else if (keyboard.isControlPressed || keyboard.isMetaPressed) {
        if (!_selected.remove(e.path)) _selected.add(e.path);
        _anchor = e.path;
      } else {
        _selected
          ..clear()
          ..add(e.path);
        _anchor = e.path;
      }
      _cursor = e.path;
    });
    _focus.requestFocus();
  }

  /// Selects from the anchor to [to], whichever comes first.
  void _selectRange(String to) {
    final visible = _visible;
    final b = visible.indexWhere((e) => e.path == to);
    var a = visible.indexWhere((e) => e.path == _anchor);
    if (b < 0) return;
    // The anchor is filtered out or gone.
    if (a < 0) a = b;
    _selected
      ..clear()
      ..addAll(visible.sublist(math.min(a, b), math.max(a, b) + 1).map((e) => e.path));
  }

  /// Moves the keyboard's place to row [index], selecting it, or with
  /// [extend] everything from the anchor to it.
  void _moveCursor(int index, {bool extend = false}) {
    final visible = _visible;
    if (visible.isEmpty) return;
    final path = visible[index.clamp(0, visible.length - 1)].path;
    setState(() {
      if (extend) {
        _anchor ??= _cursor ?? path;
        _selectRange(path);
      } else {
        _selected
          ..clear()
          ..add(path);
        _anchor = path;
      }
      _cursor = path;
    });
    _scrollToCursor();
  }

  int get _cursorIndex => _cursor == null ? -1 : _visible.indexWhere((e) => e.path == _cursor);

  void _scrollToCursor() {
    final index = _cursorIndex;
    if (index < 0 || !_scroll.hasClients) return;
    final position = _scroll.position;
    final top = index * _rowHeight;
    final bottom = top + _rowHeight;
    if (top < position.pixels) {
      _scroll.jumpTo(top);
    } else if (bottom > position.pixels + position.viewportDimension) {
      _scroll.jumpTo(math.min(bottom - position.viewportDimension, position.maxScrollExtent));
    }
  }

  void _selectAll() => setState(() => _selected.addAll(_visible.map((e) => e.path)));

  /// Why [name], typed for one item in a folder, is not a name there, or
  /// null when it is. A path would put the item somewhere else: joined to
  /// the folder, `a/b` goes below it, `..` above it, and `/x` anywhere.
  static String? _nameError(FileSource src, String name, {required String ifPath}) {
    final ctx = src.pathContext;
    if (name == '.' || name == '..') return '"$name" is not a name.';
    if (name.contains('/') ||
        (!src.isRemote && name.contains(ctx.separator)) ||
        ctx.isAbsolute(name) ||
        ctx.rootPrefix(name).isNotEmpty) {
      return ifPath;
    }
    return null;
  }

  Future<void> _mkdir() async {
    final src = widget.source;
    // Where it was asked for: the pane can change while the question is open.
    final dir = _dir;
    if (src == null || dir == null) return;
    final typed = await promptText(context, title: 'New folder', label: 'Name', confirmLabel: 'Create');
    final name = typed?.trim() ?? '';
    if (name.isEmpty || !mounted) return;
    final error = _nameError(src, name, ifPath: 'Folder names cannot contain path separators.');
    if (error != null) return showError(context, AppException(FailureKind.validation, error));
    final path = src.pathContext.join(dir, name);
    await guarded(context, () => src.mkdir(path));
    _showNew(path);
  }

  Future<void> _newFile() async {
    final src = widget.source;
    final dir = _dir;
    if (src == null || dir == null) return;
    final typed = await promptText(context, title: 'New file', label: 'Name', confirmLabel: 'Create');
    final name = typed?.trim() ?? '';
    if (name.isEmpty || !mounted) return;
    final error = _nameError(src, name, ifPath: 'File names cannot contain path separators.');
    if (error != null) return showError(context, AppException(FailureKind.validation, error));
    final path = src.pathContext.join(dir, name);
    await guarded(context, () => src.createFile(path));
    _showNew(path);
  }

  /// Reads the folder again with [path], just made or renamed, selected.
  void _showNew(String path) {
    final dir = _dir;
    final src = widget.source;
    if (dir == null || src == null) return;
    if (_opening != null || src.pathContext.dirname(path) != dir) return refresh();
    unawaited(_load(dir, keepSelection: true, select: path));
  }

  Future<void> _rename(FileEntry e) async {
    final src = widget.source;
    if (src == null) return;
    final typed = await promptText(
      context,
      title: 'Rename',
      label: 'New name',
      initial: e.name,
      confirmLabel: 'Rename',
    );
    final name = typed?.trim() ?? '';
    if (name.isEmpty || typed == e.name || name == e.name || !mounted) return;
    final error = _nameError(
      src,
      name,
      ifPath: 'Names cannot contain path separators; use Move to… to put it in another folder.',
    );
    if (error != null) return showError(context, AppException(FailureKind.validation, error));
    final to = src.pathContext.join(src.pathContext.dirname(e.path), name);
    final ok = await guarded(context, () async {
      await src.rename(e.path, to);
      return true;
    });
    _showNew(ok == true ? to : e.path);
  }

  /// Whether something can be started: one operation at a time on a side.
  bool _idle(FileSource src) {
    final op = ref.read(fileOperationsProvider)[src.cacheId];
    if (op == null || !op.running) return true;
    showInfo(context, 'Wait for the current ${op.kind.noun} to finish, or stop it.');
    return false;
  }

  /// Runs [step] on [entries] outside this pane, so leaving it does not stop
  /// it part way. The pane on show when it ends reads its folder again.
  void _run(
    FileOperationKind kind,
    FileSource src,
    List<FileEntry> entries,
    Future<bool> Function(FileEntry entry, OperationRun run) step,
  ) => unawaited(ref.read(fileOperationsProvider.notifier).run(kind, src, entries, step, where: widget.titleDetail));

  void _onOperation(FileOperation? before, FileOperation? now) {
    if (now == null || now.running || before == null || !before.running) return;
    refresh();
    _report(now);
    final src = widget.source;
    if (now.failed == 0 && src != null) ref.read(fileOperationsProvider.notifier).dismiss(src);
  }

  /// Says what an operation without problems left undone, if anything.
  void _report(FileOperation now) {
    if (now.stopped && now.total > 0 && now.failed == 0 && now.done < now.total) {
      final left = now.total - now.done;
      showInfo(
        context,
        now.total == 1
            ? 'Stopped before ${printable(now.name)} was finished.'
            : 'Stopped. ${now.kind.done} ${now.done} of ${plural(now.total, 'item')}; '
                  'the rest ${left == 1 ? 'is' : 'are'} '
                  '${now.kind == FileOperationKind.delete || now.kind == FileOperationKind.move ? 'still there' : 'as before'}.',
      );
    }
    if (now.skippedLinks > 0) showInfo(context, '${plural(now.skippedLinks, 'link')} left alone.');
  }

  Future<void> _move(List<FileEntry> entries) async {
    final src = widget.source;
    final dir = _dir;
    if (src == null || dir == null || entries.isEmpty || !_idle(src)) return;
    final typed = await promptText(
      context,
      title: 'Move ${plural(entries.length, 'item')} to',
      label: 'Destination folder',
      initial: dir,
      confirmLabel: 'Move',
    );
    if (typed == null || typed.trim().isEmpty || !mounted) return;
    final target = await guarded(context, () async {
      final target = await resolveTypedPath(src, dir, typed);
      final root = src.root;
      if (root != null && target != root && !src.pathContext.isWithin(root, target)) {
        throw AppException(FailureKind.validation, 'Choose a folder inside ${src.pathContext.basename(root)}.');
      }
      // Asked once, rather than failing for each item in turn.
      if (!(await src.stat(target)).isDirectory) {
        throw AppException(FailureKind.validation, '${printable(target)} is not a folder.');
      }
      return target;
    }, errorTitle: 'Could not move');
    if (target == null || target == dir || !mounted || !_idle(src)) return;
    _run(FileOperationKind.move, src, entries, (e, _) async {
      await src.rename(e.path, src.pathContext.join(target, src.pathContext.basename(e.path)));
      return true;
    });
  }

  Future<void> _delete(List<FileEntry> entries) async {
    final src = widget.source;
    if (src == null || entries.isEmpty || !_idle(src)) return;
    const shown = 10;
    final ok = await confirmDialog(
      context,
      title: 'Delete ${entries.length == 1 ? '"${printable(entries.first.name)}"' : plural(entries.length, 'item')}?',
      message: [
        if (entries.length > 1)
          [
            for (final e in entries.take(shown))
              '${printable(e.name)}${e.isDirectory && !e.isSymlink ? ' (folder)' : ''}',
            if (entries.length > shown) 'and ${entries.length - shown} more',
          ].join('\n'),
        [
          if (entries.any((e) => e.isDirectory && !e.isSymlink)) 'Folders are deleted with everything inside them.',
          if (entries.any((e) => e.isSymlink)) 'Links are removed; what they point to stays.',
          src.isRemote
              ? 'Files are removed from the server permanently.'
              : 'Files are deleted permanently (not moved to the trash).',
        ].join(' '),
      ].join('\n\n'),
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok || !mounted || !_idle(src)) return;
    _run(FileOperationKind.delete, src, entries, (e, run) => deleteTree(src, e, run));
  }

  Future<void> _copyPaths(List<FileEntry> entries) => copyText(
    context,
    entries.map((e) => e.path).join('\n'),
    entries.length == 1 ? 'Path copied' : '${entries.length} paths copied',
  );

  /// What a change of permissions or owner applies to. A link has none of
  /// its own: with one chosen by itself, [link] is what it points to; among
  /// others it is left out.
  Future<({List<FileEntry> items, FileEntry? link, int skipped})?> _toChange(
    FileSource src,
    List<FileEntry> entries,
  ) async {
    if (entries.length == 1 && entries.single.isSymlink) {
      final e = entries.single;
      final target = await guarded(context, () => src.stat(e.path), errorTitle: 'Could not follow the link');
      return target == null ? null : (items: entries, link: target, skipped: 0);
    }
    final items = [
      for (final e in entries)
        if (!e.isSymlink) e,
    ];
    if (items.isEmpty) {
      showInfo(context, 'Links have no permissions or owner of their own. Choose one link to change its target.');
      return null;
    }
    return (items: items, link: null, skipped: entries.length - items.length);
  }

  Future<void> _permissions(List<FileEntry> entries) async {
    final src = widget.source;
    if (src == null || entries.isEmpty || !_idle(src)) return;
    final to = await _toChange(src, entries);
    if (to == null || !mounted) return;
    final choice = await showPermissionsDialog(context, to.items, linkTarget: to.link, skippedLinks: to.skipped);
    if (choice == null || !mounted || !_idle(src)) return;
    _run(
      FileOperationKind.permissions,
      src,
      to.items,
      (e, run) =>
          changePermissions(src, e, run, files: choice.files, folders: choice.folders, recursive: choice.recursive),
    );
  }

  Future<void> _owner(List<FileEntry> entries) async {
    final src = widget.source;
    if (src == null || entries.isEmpty || !_idle(src)) return;
    final to = await _toChange(src, entries);
    if (to == null || !mounted) return;
    final choice = await showOwnerDialog(context, to.items, linkTarget: to.link, skippedLinks: to.skipped);
    if (choice == null || !mounted || !_idle(src)) return;
    _run(
      FileOperationKind.owner,
      src,
      to.items,
      (e, run) => changeOwner(src, e, run, uid: choice.uid, gid: choice.gid, recursive: choice.recursive),
    );
  }

  Future<void> _terminalIn(String dir) async {
    final open = widget.onOpenTerminal;
    if (open == null) return;
    if (!canTypeFolder(dir)) {
      return showError(
        context,
        AppException(
          FailureKind.validation,
          'This folder\'s path has characters that are not safe to type into a terminal.',
          hint: 'Open a terminal and go there yourself.',
        ),
      );
    }
    await guarded(context, () => open(dir), errorTitle: 'Could not open a terminal');
  }

  /// Shows the cached size of [e] when there is one, labelled as cached;
  /// otherwise measures it. Never runs unless the user asks.
  void _showSize(FileEntry e) {
    final src = widget.source;
    if (src == null || !e.isDirectory) return;
    final cached = ref.read(directorySizeCacheProvider.notifier).lookup(src.cacheId, e.path);
    if (cached != null) {
      _sizeCancel?.cancel();
      // Let go of, so that its last word does not replace this result.
      _sizeCancel = null;
      setState(() => _size = cached);
      return;
    }
    unawaited(_calculateSize(e.path, e.name));
  }

  Future<void> _calculateSize(String path, String name) async {
    final src = widget.source;
    if (src == null) return;
    _sizeCancel?.cancel();
    final cancel = _sizeCancel = SizeCancellation();
    setState(() {
      _size = DirectorySizeResult(
        path: path,
        name: name,
        status: DirectorySizeStatus.running,
        bytes: 0,
        files: 0,
        directories: 0,
        symlinks: 0,
        unreadable: const [],
        elapsed: Duration.zero,
        startedAt: DateTime.now(),
        currentPath: path,
      );
    });
    final result = await DirectorySizeCalculator(source: src.sizeWalker).run(
      path,
      name: name,
      cancellation: cancel,
      onProgress: (progress) {
        if (mounted && identical(_sizeCancel, cancel)) setState(() => _size = progress);
      },
    );
    if (!mounted || !identical(_sizeCancel, cancel)) return;
    _sizeCancel = null;
    if (src == widget.source) ref.read(directorySizeCacheProvider.notifier).store(src.cacheId, result);
    setState(() => _size = result);
  }

  void _cancelSize({bool dismiss = false}) {
    _sizeCancel?.cancel();
    if (dismiss) {
      _sizeCancel = null;
      _size = null;
    }
  }

  /// The folder a toolbar size request means: the one selected folder, or
  /// the folder on show.
  FileEntry? get _sizeTarget {
    final sel = selection;
    if (sel.length == 1 && sel.first.isDirectory) return sel.first;
    final dir = _dir;
    final src = widget.source;
    if (dir == null || src == null) return null;
    final name = src.pathContext.basename(dir);
    return FileEntry(name: name.isEmpty ? dir : name, path: dir, isDirectory: true);
  }

  static MenuButton _item(IconData icon, String text, VoidCallback onPressed) =>
      MenuButton(leading: Icon(icon, size: 14), onPressed: (_) => onPressed(), child: Text(text));

  /// What can be done with [e] and the rest of the selection it is part of,
  /// or with the selection when [e] is null.
  ///
  /// [selected] is the selection when the caller has it already: the list
  /// builds a menu for each row it shows, and working the selection out
  /// again for each would cost as much as the whole folder per row.
  List<MenuItem> _entryMenu(FileEntry? e, [List<FileEntry>? selected]) {
    final src = widget.source;
    final sel = selected ?? selection;
    final targets = e != null && !_selected.contains(e.path) ? [e] : sel;
    if (src == null || targets.isEmpty) return const [];
    // Rename and the like act on the row itself.
    final one = e ?? (targets.length == 1 ? targets.single : null);
    return [
      if (one != null && one.isDirectory) ...[
        _item(LucideIcons.folderOpen, 'Open', () => _open(one)),
        if (widget.onOpenTerminal != null)
          _item(LucideIcons.squareTerminal, 'Open terminal here', () => _terminalIn(one.path)),
        _item(LucideIcons.sigma, 'Calculate folder size', () => _showSize(one)),
      ],
      if (one != null && _canPreview(one)) ...[
        _item(LucideIcons.eye, 'Preview', () => _preview(one)),
        if (_canEdit(one)) _item(LucideIcons.filePen, 'Edit', () => _edit(one)),
        if (widget.onCompareFile case final compare?)
          _item(
            LucideIcons.fileDiff,
            src.isRemote ? 'Compare with $thisDevice…' : 'Compare with the server…',
            () => unawaited(compare(one)),
          ),
      ],
      _item(
        src.isRemote ? LucideIcons.download : LucideIcons.upload,
        widget.transferLabel ?? 'Transfer',
        () => widget.onTransfer(targets),
      ),
      if (one != null) _item(LucideIcons.pencil, 'Rename…', () => _rename(one)),
      _item(LucideIcons.folderInput, 'Move to…', () => _move(targets)),
      if (src.hasPermissions) _item(LucideIcons.lock, 'Permissions…', () => _permissions(targets)),
      if (src.hasOwners) _item(LucideIcons.userCog, 'Owner…', () => _owner(targets)),
      if (src.root != null && one != null && !one.isDirectory)
        _item(LucideIcons.fileDown, 'Save to phone…', () => _saveToPhone([one])),
      _item(LucideIcons.clipboard, targets.length == 1 ? 'Copy path' : 'Copy paths', () => _copyPaths(targets)),
      const MenuDivider(),
      _item(LucideIcons.trash2, 'Delete…', () => _delete(targets)),
    ];
  }

  /// What can be done in the folder on show.
  List<MenuItem> _folderMenu() {
    final src = widget.source;
    final dir = _dir;
    if (src == null) return const [];
    final sel = selection;
    return [
      // For the keyboard, which has no right click.
      if (sel.isNotEmpty && !Layout.isTouch(context)) ...[
        MenuButton(
          leading: const Icon(LucideIcons.copyCheck, size: 14),
          subMenu: _entryMenu(null, sel),
          child: Text('${sel.length} selected'),
        ),
        const MenuDivider(),
      ],
      _item(LucideIcons.folderPlus, 'New folder…', _mkdir),
      _item(LucideIcons.filePlus, 'New file…', _newFile),
      const MenuDivider(),
      _item(LucideIcons.listFilter, 'Filter this folder', _openFilter),
      _item(LucideIcons.folderSearch, 'Search in all folders below…', _search),
      const MenuDivider(),
      MenuButton(
        leading: const Icon(LucideIcons.arrowUpDown, size: 14),
        subMenu: [
          for (final k in FileSortKey.values)
            _item(k == _sortKey ? LucideIcons.check : LucideIcons.minus, k.label, () => _sort(k, descending: false)),
          const MenuDivider(),
          _item(
            _descending ? LucideIcons.check : LucideIcons.minus,
            'Reverse order',
            () => _sort(_sortKey, descending: !_descending),
          ),
        ],
        child: const Text('Sort by'),
      ),
      _item(
        _showHidden ? LucideIcons.eyeOff : LucideIcons.eye,
        _showHidden ? 'Hide hidden files' : 'Show hidden files',
        () => _setShowHidden(!_showHidden),
      ),
      _item(LucideIcons.copyCheck, 'Select all', _selectAll),
      const MenuDivider(),
      if (dir != null) ...[
        if (widget.onOpenTerminal != null)
          _item(LucideIcons.squareTerminal, 'Open terminal here', () => _terminalIn(dir)),
        if (src.root == null) ...[
          _item(LucideIcons.pencilLine, 'Type a path', _editPath),
          _item(
            LucideIcons.clipboard,
            'Copy this folder\'s path',
            () => unawaited(copyText(context, dir, 'Path copied')),
          ),
        ],
      ],
      _item(LucideIcons.refreshCw, 'Refresh', refresh),
    ];
  }

  List<MenuItem> _rowMenu(FileEntry e, [List<FileEntry>? selected]) => [
    ..._entryMenu(e, selected),
    const MenuDivider(),
    _item(LucideIcons.folderPlus, 'New folder…', _mkdir),
    _item(LucideIcons.filePlus, 'New file…', _newFile),
    _item(LucideIcons.refreshCw, 'Refresh', refresh),
  ];

  Widget _touchRow(BuildContext context, FileEntry e) {
    final cs = Theme.of(context).colorScheme;
    final selected = _selected.contains(e.path);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _touchTap(e),
      onLongPress: () => _toggle(e),
      child: Container(
        padding: EdgeInsets.only(left: selected ? Space.lg - selectedEdge : Space.lg),
        decoration: fileRowDecoration(context, selected: selected),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                container: true,
                button: true,
                selected: selected,
                label: fileRowLabel(e),
                onTap: () => _touchTap(e),
                onLongPress: () => _toggle(e),
                excludeSemantics: true,
                child: Row(
                  children: [
                    Icon(
                      selected ? LucideIcons.circleCheck : fileIcon(e),
                      size: 20,
                      color: selected ? AppTheme.accentText(context) : fileIconColor(cs, e),
                    ),
                    const SizedBox(width: Space.md),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          FileName(e),
                          Row(
                            children: [
                              if (e.size != null) Text(formatBytes(e.size!), style: fileFigures).xSmall().muted(),
                              if (e.size != null && e.modified != null) const SizedBox(width: Space.md),
                              if (e.modified != null)
                                Flexible(
                                  flex: 3,
                                  child: Text(
                                    formatDateTime(e.modified!),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: fileFigures,
                                  ).xSmall().muted(),
                                ),
                              if (e.mode != null) ...[
                                const SizedBox(width: Space.md),
                                Flexible(
                                  flex: 2,
                                  child: Text(
                                    fileModeText(e),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontFamily: monoFont),
                                  ).xSmall().muted(),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            MenuIconButton(items: () => _rowMenu(e), tooltip: 'More actions for ${printable(e.name)}'),
          ],
        ),
      ),
    );
  }

  Widget _selectionBar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sel = selection;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
      decoration: BoxDecoration(
        color: cs.card,
        border: Border(top: BorderSide(color: cs.border)),
      ),
      child: Row(
        children: [
          IconAction(icon: LucideIcons.x, tooltip: 'Clear selection', onPressed: () => setState(_selected.clear)),
          Expanded(child: Text('${sel.length} selected').small()),
          if (widget.source?.root != null && sel.every((e) => !e.isDirectory))
            IconAction(icon: LucideIcons.fileDown, tooltip: 'Save to phone…', onPressed: () => _saveToPhone(sel)),
          IconAction(icon: LucideIcons.trash2, tooltip: 'Delete…', onPressed: () => _delete(sel)),
          MenuIconButton(
            items: () => [
              ..._entryMenu(null),
              const MenuDivider(),
              _item(LucideIcons.copyCheck, 'Select all', _selectAll),
            ],
            tooltip: 'More for the selection',
          ),
          const SizedBox(width: Space.xs),
          PrimaryButton(
            leading: Icon(widget.source?.isRemote == true ? LucideIcons.download : LucideIcons.upload, size: 14),
            onPressed: () {
              widget.onTransfer(sel);
              setState(_selected.clear);
            },
            child: Text(widget.transferLabel ?? 'Transfer'),
          ),
        ],
      ),
    );
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    // Only while the list itself has focus: in the path field, Backspace,
    // Delete, Enter, the arrows and select-all edit the text.
    if (FocusManager.instance.primaryFocus != _focus) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final shift = keyboard.isShiftPressed;
    final command = keyboard.isControlPressed || keyboard.isMetaPressed;
    final key = event.logicalKey;

    final alt = keyboard.isAltPressed;
    if (alt && (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight)) {
      if (event is KeyDownEvent) key == LogicalKeyboardKey.arrowLeft ? _goBack() : _goForward();
      return KeyEventResult.handled;
    }
    if (alt && key == LogicalKeyboardKey.arrowUp) {
      if (event is KeyDownEvent) _up();
      return KeyEventResult.handled;
    }

    // Held down, these go on moving; were a repeat ignored here, it would
    // move the focus out of the list instead.
    final page = _scroll.hasClients ? math.max(1, _scroll.position.viewportDimension ~/ _rowHeight - 1) : 10;
    final at = _cursorIndex;
    final to = switch (key) {
      LogicalKeyboardKey.arrowDown => at + 1,
      LogicalKeyboardKey.arrowUp => at < 0 ? 0 : at - 1,
      LogicalKeyboardKey.pageDown => math.max(at, 0) + page,
      LogicalKeyboardKey.pageUp => at - page,
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => _visible.length - 1,
      _ => null,
    };
    if (to != null && !alt) {
      _moveCursor(to, extend: shift);
      return KeyEventResult.handled;
    }

    final VoidCallback? act = switch (key) {
      LogicalKeyboardKey.delete => () => _delete(selection),
      // The key a Mac keyboard has in place of Delete.
      LogicalKeyboardKey.backspace when keyboard.isMetaPressed => () => _delete(selection),
      LogicalKeyboardKey.backspace => _up,
      LogicalKeyboardKey.f2 => () {
        if (selection case [final only]) _rename(only);
      },
      LogicalKeyboardKey.f4 when !alt => () {
        if (selection case [final only]) unawaited(_edit(only));
      },
      LogicalKeyboardKey.f5 => refresh,
      LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter => () {
        if (selection case [final only]) only.isDirectory ? _open(only) : _preview(only);
      },
      LogicalKeyboardKey.escape when selection.isNotEmpty || _filtering => () => setState(() {
        selection.isNotEmpty ? _selected.clear() : _closeFilter();
      }),
      LogicalKeyboardKey.keyA when command => _selectAll,
      LogicalKeyboardKey.keyF when command && !shift => _openFilter,
      LogicalKeyboardKey.keyL when command && !shift => _editPath,
      _ => null,
    };
    if (act == null) return KeyEventResult.ignored;
    if (event is KeyDownEvent) act();
    return KeyEventResult.handled;
  }

  /// The pane's name, and the connection's on the remote side.
  Widget _title(BuildContext context) => Semantics(
    header: true,
    child: Text.rich(
      TextSpan(
        text: widget.title,
        children: [
          if (widget.source != null && (widget.titleDetail ?? '').isNotEmpty)
            TextSpan(
              text: ': ${widget.titleDetail}',
              style: TextStyle(color: Theme.of(context).colorScheme.mutedForeground, fontWeight: FontWeight.w400),
            ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
    ),
  );

  Widget _pathBar(double height) => SizedBox(
    height: height,
    child: PathBar(
      source: widget.source,
      dir: _dir,
      editing: _editingPath,
      onOpen: (dir) => unawaited(_load(dir)),
      onSubmit: (typed) => unawaited(_openTyped(typed)),
      onEdit: widget.source == null || widget.source!.root != null ? null : _editPath,
      onEditDone: () => setState(() => _editingPath = false),
    ),
  );

  /// Desktop: what to do on one line, where to go on the next. A phone has
  /// one line, with the rest in its menu.
  Widget _toolbar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final src = widget.source;
    final touch = Layout.isTouch(context);
    // Heights grow with the text size, so large text is not cut off; at the
    // usual size they stay as designed.
    final pathHeight = math.max(touch ? Targets.minTouch : 28.0, MediaQuery.textScalerOf(context).scale(12) * 1.5 + 10);
    final barHeight = math.max(touch ? 48.0 : 34.0, pathHeight + 4);
    final up = IconAction(
      icon: LucideIcons.arrowUp,
      tooltip: 'Parent folder (Backspace)',
      onPressed: src == null ? null : _up,
    );
    final home = IconAction(
      icon: LucideIcons.house,
      tooltip: 'Home folder',
      onPressed: src == null ? null : () => unawaited(_goHome()),
    );
    final addFiles = [
      if (src?.root != null)
        IconAction(icon: LucideIcons.filePlus, tooltip: 'Add files from this phone', onPressed: _addFiles),
    ];
    void size() {
      final t = _sizeTarget;
      if (t != null) _showSize(t);
    }

    Widget bar(List<Widget> children, {bool line = true}) => Container(
      height: barHeight,
      padding: const EdgeInsets.symmetric(horizontal: Space.xs),
      decoration: line
          ? BoxDecoration(
              border: Border(bottom: BorderSide(color: cs.border)),
            )
          : null,
      child: Row(children: children),
    );

    if (Layout.isPhone(context)) {
      return bar([
        up,
        home,
        Expanded(child: _pathBar(pathHeight)),
        ...addFiles,
        MenuIconButton(
          items: () => [
            if (_back.isNotEmpty) _item(LucideIcons.arrowLeft, 'Back', _goBack),
            if (_forward.isNotEmpty) _item(LucideIcons.arrowRight, 'Forward', _goForward),
            ..._folderMenu(),
            if (src != null && _dir != null) _item(LucideIcons.sigma, 'Calculate folder size', size),
          ],
        ),
      ]);
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        bar(line: false, [
          const SizedBox(width: Space.sm),
          Expanded(child: _title(context)),
          ...addFiles,
          IconAction(
            icon: LucideIcons.listFilter,
            tooltip: 'Filter this folder (Ctrl+F)',
            color: _filtering ? AppTheme.accentText(context) : null,
            onPressed: src == null ? null : () => _filtering ? setState(_closeFilter) : _openFilter(),
          ),
          IconAction(icon: LucideIcons.refreshCw, tooltip: 'Refresh (F5)', onPressed: src == null ? null : refresh),
          IconAction(icon: LucideIcons.folderPlus, tooltip: 'New folder', onPressed: src == null ? null : _mkdir),
          IconAction(
            icon: LucideIcons.sigma,
            tooltip: 'Calculate size of the selected or current folder',
            onPressed: src == null || _dir == null ? null : size,
          ),
          IconAction(
            icon: _showHidden ? LucideIcons.eye : LucideIcons.eyeOff,
            tooltip: _showHidden ? 'Hide hidden files' : 'Show hidden files',
            onPressed: () => _setShowHidden(!_showHidden),
          ),
          if (src != null) MenuIconButton(items: _folderMenu, icon: LucideIcons.ellipsis, size: touch ? 18 : 15),
        ]),
        bar([
          IconAction(
            icon: LucideIcons.arrowLeft,
            tooltip: 'Back (Alt+Left)',
            onPressed: _back.isEmpty ? null : _goBack,
          ),
          IconAction(
            icon: LucideIcons.arrowRight,
            tooltip: 'Forward (Alt+Right)',
            onPressed: _forward.isEmpty ? null : _goForward,
          ),
          up,
          home,
          const SizedBox(width: Space.xs),
          Expanded(child: _pathBar(pathHeight)),
          if (src != null && src.root == null && !_editingPath)
            IconAction(icon: LucideIcons.pencilLine, tooltip: 'Type a path (Ctrl+L)', onPressed: _editPath),
        ]),
      ],
    );
  }

  Widget _filterBar(BuildContext context, int shown) => Container(
    padding: const EdgeInsets.fromLTRB(Space.md, Space.xs, Space.xs, Space.xs),
    decoration: BoxDecoration(
      border: Border(bottom: BorderSide(color: Theme.of(context).colorScheme.border)),
    ),
    child: Row(
      children: [
        Expanded(
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () {
                setState(_closeFilter);
                _focus.requestFocus();
              },
              // On to the files found.
              const SingleActivator(LogicalKeyboardKey.arrowDown): () {
                _focus.requestFocus();
                _moveCursor(0);
              },
            },
            child: Semantics(
              label: 'Filter this folder by name',
              child: TextField(
                controller: _filter,
                focusNode: _filterFocus,
                placeholder: const Text('Part of a name'),
                style: const TextStyle(fontSize: TypeScale.body),
                onChanged: (_) => setState(() => _shown = null),
              ),
            ),
          ),
        ),
        const SizedBox(width: Space.sm),
        Semantics(liveRegion: true, child: Text('$shown of ${_entries.length}', style: fileFigures).xSmall().muted()),
        IconAction(icon: LucideIcons.x, tooltip: 'Close the filter', onPressed: () => setState(_closeFilter)),
      ],
    ),
  );

  /// Says that a folder did not open, or the one on show could not be read
  /// again, over a list that would otherwise look current.
  Widget _errorStrip(AppException error) => Padding(
    padding: const EdgeInsets.all(Space.sm),
    child: Row(
      children: [
        Expanded(
          child: ErrorPanel(
            message: error.message,
            hint: error.hint ?? (_failed == _dir ? 'The list below may be out of date.' : null),
            onRetry: _failed == null ? null : () => unawaited(_load(_failed!, keepSelection: _failed == _dir)),
          ),
        ),
        IconAction(icon: LucideIcons.x, tooltip: 'Dismiss', onPressed: () => setState(() => _error = null)),
      ],
    ),
  );

  /// How many are selected, and how much the files among them take. What
  /// folders hold is not known here, so with only folders nothing is said.
  static String _selectionText(List<FileEntry> selected) {
    final files = selected.where((e) => !e.isDirectory);
    final count = '${formatCount(selected.length)} selected';
    if (files.isEmpty) return count;
    final size = formatBytes(files.fold<int>(0, (s, e) => s + (e.size ?? 0)));
    return files.length == selected.length ? '$count, $size' : '$count, $size in files';
  }

  /// What stands in place of the list, or null when there is one to show.
  Widget? _placeholder(BuildContext context, List<FileEntry> visible) {
    final src = widget.source;
    if (src == null) {
      return EmptyState(
        icon: LucideIcons.cloudOff,
        title: 'Not connected',
        message: widget.whenNotConnected ?? 'Choose a server above to browse its files.',
      );
    }
    if (_error case final error? when _entries.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(Space.lg),
        child: ErrorPanel(
          message: error.message,
          hint: error.hint,
          onRetry: () => unawaited(_failed == null ? _init() : _load(_failed!)),
        ),
      );
    }
    if (_loading && _entries.isEmpty) return const LoadingState();
    if (visible.isNotEmpty) return null;
    if (_filter.text.trim().isNotEmpty) {
      return EmptyState(
        icon: LucideIcons.listFilter,
        title: 'No names match the filter',
        action: OutlineButton(onPressed: () => setState(_closeFilter), child: const Text('Clear the filter')),
      );
    }
    if (_entries.isNotEmpty) {
      // Only hidden files: say so, rather than look empty.
      return EmptyState(
        icon: LucideIcons.eyeOff,
        title: 'Only hidden files here',
        action: OutlineButton(onPressed: () => _setShowHidden(true), child: const Text('Show hidden files')),
      );
    }
    return EmptyState(
      icon: LucideIcons.folderOpen,
      title: 'Empty folder',
      message: src.root != null
          ? 'Files you download appear here. Add files from this phone to upload them.'
          : (Layout.isTouch(context) ? null : 'Drag files here, or create a folder.'),
      action: src.root == null ? null : OutlineButton(onPressed: _addFiles, child: const Text('Add files…')),
    );
  }

  Widget _desktopRow(
    BuildContext context,
    FileEntry e, {
    required bool odd,
    required bool cursor,
    required List<FileEntry> selected,
    required FileColumns columns,
    required DirectorySizeResult? measured,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final sel = _selected.contains(e.path);
    final row = Semantics(
      container: true,
      button: true,
      selected: sel,
      label: fileRowLabel(e),
      onTap: () => _tap(e),
      excludeSemantics: true,
      child: GestureDetector(
        onTap: () => _click(e),
        child: Container(
          padding: EdgeInsets.only(left: sel ? Space.md - selectedEdge : Space.md, right: Space.md),
          decoration: fileRowDecoration(context, selected: sel, rest: odd ? cs.muted.withValues(alpha: 0.18) : null),
          // The keyboard cursor, while the list has focus.
          foregroundDecoration: cursor ? BoxDecoration(border: Border.all(color: cs.ring)) : null,
          child: FileRowCells(entry: e, columns: columns, measured: measured),
        ),
      ),
    );
    final dragEntries = sel ? selected : [e];
    return ContextMenu(
      items: _rowMenu(e, selected),
      child: Draggable<FileDragData>(
        data: FileDragData(remote: widget.source!.isRemote, entries: dragEntries),
        dragAnchorStrategy: pointerDragAnchorStrategy,
        feedback: Container(
          padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
          decoration: BoxDecoration(
            color: cs.popover,
            border: Border.all(color: cs.border),
            borderRadius: BorderRadius.circular(theme.radiusMd),
          ),
          child: Text(
            dragEntries.length == 1 ? printable(dragEntries.first.name) : plural(dragEntries.length, 'item'),
            style: TextStyle(fontSize: 12, color: cs.foreground),
          ),
        ),
        child: row,
      ),
    );
  }

  Widget _statusBar(BuildContext context, List<FileEntry> visible, List<FileEntry> selected) => Container(
    height: math.max(22, MediaQuery.textScalerOf(context).scale(12) * 1.4 + 4),
    padding: const EdgeInsets.symmetric(horizontal: Space.md),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: Theme.of(context).colorScheme.border)),
    ),
    alignment: Alignment.centerLeft,
    child: widget.source == null
        ? null
        : Row(
            children: [
              Text(plural(visible.length, 'item'), style: fileFigures).xSmall().muted(),
              if (selected.isNotEmpty) ...[
                const SizedBox(width: Space.md),
                Flexible(
                  child: Text(
                    _selectionText(selected),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: fileFigures,
                  ).xSmall().muted(),
                ),
              ],
            ],
          ),
  );

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final src = widget.source;
    final visible = _visible;
    final selected = [
      for (final e in visible)
        if (_selected.contains(e.path)) e,
    ];
    final remote = src?.isRemote ?? false;
    final touch = Layout.isTouch(context);
    final scaler = MediaQuery.textScalerOf(context);
    // Watched so a measured folder shows its cached size in the list.
    final cache = ref.watch(directorySizeCacheProvider);
    final id = src?.cacheId;
    final operation = ref.watch(fileOperationsProvider.select((m) => m[id]));
    ref.listen<FileOperation?>(fileOperationsProvider.select((m) => m[id]), _onOperation);

    final placeholder = _placeholder(context, visible);
    _rowHeight = touch
        ? math.max(56, scaler.scale(14) * 1.3 + scaler.scale(12) * 1.3 + 12)
        : math.max(26, scaler.scale(13) + 10);
    final cursor = _focus.hasPrimaryFocus ? _cursor : null;

    // The folder's own menu covers only the room the rows leave free: were
    // it behind them, holding the button on a row would open both.
    Widget withFolderMenu(Widget body, {double from = 0}) => touch
        ? body
        : Stack(
            fit: StackFit.expand,
            children: [
              body,
              Positioned.fill(
                top: from,
                child: ContextMenu(items: _folderMenu(), child: const SizedBox.expand()),
              ),
            ],
          );

    Widget list(FileColumns columns) => placeholder != null
        ? withFolderMenu(placeholder)
        : withFolderMenu(
            from: visible.length * _rowHeight,
            ListView.builder(
              controller: _scroll,
              itemExtent: _rowHeight,
              itemCount: visible.length,
              itemBuilder: (context, i) => touch
                  ? _touchRow(context, visible[i])
                  : _desktopRow(
                      context,
                      visible[i],
                      odd: i.isOdd,
                      cursor: visible[i].path == cursor,
                      selected: selected,
                      columns: columns,
                      measured: id == null ? null : cache[DirectorySizeCache.key(id, visible[i].path)],
                    ),
            ),
          );

    Widget dropArea(Widget body) {
      Widget pane = DragTarget<FileDragData>(
        onWillAcceptWithDetails: (d) => src != null && widget.onReceive != null && d.data.remote != remote,
        onAcceptWithDetails: (d) => widget.onReceive!(d.data.entries),
        builder: (context, candidates, _) => Container(
          decoration: BoxDecoration(
            border: Border.all(
              color: candidates.isNotEmpty || _dropHover ? cs.primary : const Color(0x00000000),
              width: 1.5,
            ),
          ),
          child: body,
        ),
      );
      if (widget.onOsDrop != null) {
        pane = DropTarget(
          // The plugin finds targets by position, so it reaches this pane
          // through the lock screen.
          enable: src != null && !ref.watch(appLockProvider.select((s) => s.locked)),
          onDragEntered: (_) => setState(() => _dropHover = true),
          onDragExited: (_) => setState(() => _dropHover = false),
          onDragDone: (d) {
            setState(() => _dropHover = false);
            if (_dir != null) widget.onOsDrop!(d.files.map((f) => f.path).toList(), _dir!);
          },
          child: pane,
        );
      }
      return pane;
    }

    final sel = selected.isNotEmpty;
    return Focus(
      focusNode: _focus,
      onKeyEvent: _onKey,
      child: Listener(
        // The side buttons of a mouse, as in a web browser.
        onPointerDown: (e) {
          if (e.buttons == kBackMouseButton) _goBack();
          if (e.buttons == kForwardMouseButton) _goForward();
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _toolbar(context),
            if (_filtering) _filterBar(context, visible.length),
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  final columns = FileColumns.fit(
                    box.maxWidth,
                    permissions: src?.hasPermissions ?? true,
                    owner: remote,
                    scaler: scaler,
                  );
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Takes what it needs of the list's room, and scrolls
                      // where a low pane or a long path leaves too little.
                      if (_error != null && _entries.isNotEmpty)
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: math.max(
                              0,
                              box.maxHeight - (touch ? 0 : FileListHeader.heightFor(scaler)) - (_loading ? 1 : 0),
                            ),
                          ),
                          child: SingleChildScrollView(child: _errorStrip(_error!)),
                        ),
                      if (!touch)
                        FileListHeader(columns: columns, sortKey: _sortKey, descending: _descending, onSort: _sort),
                      if (_loading && _entries.isNotEmpty) const LinearProgressIndicator(minHeight: 1),
                      Expanded(child: dropArea(list(columns))),
                    ],
                  );
                },
              ),
            ),
            if (touch && sel) _selectionBar(context),
            if (operation != null && (operation.running || operation.failed > 0))
              FileOperationBar(
                operation: operation,
                onStop: () => ref.read(fileOperationsProvider.notifier).stop(src!),
                onDismiss: () => ref.read(fileOperationsProvider.notifier).dismiss(src!),
              ),
            if (_size != null)
              DirectorySizePanel(
                result: _size!,
                onCancel: () => setState(_cancelSize),
                onRecalculate: () => unawaited(_calculateSize(_size!.path, _size!.name)),
                onDismiss: () => setState(() => _cancelSize(dismiss: true)),
              ),
            _statusBar(context, visible, selected),
          ],
        ),
      ),
    );
  }
}
