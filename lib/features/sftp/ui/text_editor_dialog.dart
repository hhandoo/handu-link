import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../app/unsaved_edits.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/platform/android_bridge.dart';
import '../../../core/platform/platform_info.dart';
import '../../../core/utilities/format.dart';
import '../../../domain/entities/activity_event.dart';
import '../../../domain/entities/transfer.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/responsive.dart';
import '../../settings/app_lock.dart';
import '../file_source.dart';
import '../sftp_session.dart';
import '../text_content.dart';
import '../text_file_edit.dart';
import '../transfer_connections.dart';
import '../transfer_task.dart';
import 'file_preview_dialog.dart';
import 'text_editor_field.dart';

/// Opens [entry] for editing and returns whether anything was saved. A file
/// that cannot be edited without damage is shown read only instead, with the
/// reason. [where] names the server for the activity history.
Future<bool> showTextEditor(BuildContext context, FileSource source, FileEntry entry, {String? where}) async {
  // A route of its own: dialogs keep a margin, which a phone has no room for.
  // A click beside the editor does not close it.
  final result = await Navigator.of(context, rootNavigator: true).push(
    PageRouteBuilder<Object>(
      opaque: false,
      transitionDuration: Motion.duration(context, const Duration(milliseconds: 150)),
      reverseTransitionDuration: Motion.duration(context, const Duration(milliseconds: 150)),
      transitionsBuilder: (_, animation, _, child) => FadeTransition(opacity: animation, child: child),
      pageBuilder: (_, _, _) => MenuHost(
        child: _TextEditorDialog(source: source, entry: entry, where: where),
      ),
    ),
  );
  if (result is NotEditable && context.mounted) {
    await showFilePreview(context, source, entry, note: result.message);
  }
  return result == true;
}

enum _ConflictChoice { overwrite, reload, saveAs }

class _TextEditorDialog extends ConsumerStatefulWidget {
  const _TextEditorDialog({required this.source, required this.entry, this.where});
  final FileSource source;
  final FileEntry entry;
  final String? where;

  @override
  ConsumerState<_TextEditorDialog> createState() => _TextEditorDialogState();
}

class _TextEditorDialogState extends ConsumerState<_TextEditorDialog> {
  final _text = TextEditorController();
  final _undo = UndoHistoryController();
  final _focus = FocusNode(debugLabel: 'text-editor');
  final _field = GlobalKey<TextEditorFieldState>();
  final _query = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'text-editor-find');

  /// Kept for [dispose], where ref may no longer be used.
  late final UnsavedEdits _unsaved;

  TextFileEdit? _edit;
  AppException? _loadError;

  /// The text as last read or saved, and as last seen in the field.
  String _savedText = '';
  String _lastText = '';
  bool _modified = false;

  bool _saving = false;
  bool _savedOnce = false;
  AppException? _saveError;

  /// What the user agreed to for this file, asked once.
  final _ways = <SaveHurdle, SaveWay>{};

  bool? _wrap;
  bool _finding = false;
  List<int> _matches = const [];
  int _match = -1;

  FileSource get _source => widget.source;
  String get _name => printable(_source.pathContext.basename(_edit?.path ?? widget.entry.path));

  /// The files as they can be reached now: through the connection the pane
  /// has at the moment, which is a new one after a reconnect. Null while
  /// there is none.
  FileSource? _reach(SftpSessionState session) {
    if (_source is! RemoteFileSource || session.choice == null && session.source == null) return _source;
    return session.choice == _source.cacheId && session.isConnected ? session.source : null;
  }

  /// The server the text was read from, or the one the user agreed to since.
  TransferServer? _server;

  TransferServer? _serverOf(SftpSessionState session) => switch (session.connection) {
    final c? when _source is RemoteFileSource => TransferTask.serverOf(c),
    _ => null,
  };

  bool _hasMoved(TransferServer? now) => switch (_server) {
    final began? when now != null => serverMoved(began, now) != null,
    _ => false,
  };

  /// The saved connection may lead to another server after a reconnect: the
  /// text goes there, and that one's file comes here, only when the user
  /// says so.
  Future<bool> _agreedToServer() async {
    while (mounted) {
      final now = _serverOf(ref.read(sftpSessionProvider));
      if (!_hasMoved(now)) return true;
      final began = _server!;
      final there = now!.address == began.address ? '${now.address}, with another host key' : now.address;
      final agreed = await confirmDialog(
        context,
        title: 'Is this still the right server?',
        message: 'You opened "$_name" on ${began.address}. The connection now leads to $there.',
        confirmLabel: 'Use this server',
        destructive: true,
      );
      if (!agreed) return false;
      _server = now;
      _ways.clear();
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _unsaved = ref.read(unsavedEditsProvider);
    _text.addListener(_onText);
    _query.addListener(_onQuery);
    unawaited(_load());
  }

  @override
  void dispose() {
    _unsaved.clear(this);
    _text.dispose();
    _undo.dispose();
    _focus.dispose();
    _query.dispose();
    _queryFocus.dispose();
    super.dispose();
  }

  /// Whether closing would close this editor: not a dialog over it, nor the
  /// page below while the editor fades out.
  bool get _isOnTop => ModalRoute.of(context)?.isCurrent ?? false;

  // --------------------------------------------------------------- the text

  Future<void> _load() async {
    setState(() => _loadError = null);
    try {
      final session = ref.read(sftpSessionProvider);
      final source = _reach(session);
      if (source == null) throw _notConnected();
      final edit = await TextFileEdit.open(source, widget.entry.path);
      if (!mounted) return;
      _server = _serverOf(session);
      _show(edit);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    } on NotEditable catch (e) {
      if (!mounted) return;
      _isOnTop ? Navigator.of(context).pop(e) : setState(() => _loadError = e);
    } on Object catch (e) {
      if (mounted) setState(() => _loadError = AppException.from(e));
    }
  }

  /// Puts the text of [edit], just read, in the field.
  void _show(TextFileEdit edit) {
    final text = edit.content.text;
    // Not an edit: the line ends belong to the new text already.
    _lastText = _savedText = text;
    setState(() {
      _edit = edit;
      _saveError = null;
      _text.value = TextEditingValue(text: text, selection: const TextSelection.collapsed(offset: 0));
      _setModified();
    });
    if (_finding) _search();
  }

  void _onText() {
    final text = _text.text;
    if (identical(text, _lastText)) return;
    if (text != _lastText) {
      _edit?.content.edited(_lastText, text);
      _lastText = text;
      if (_finding) _search();
    }
    if (_modified != (text != _savedText)) setState(_setModified);
  }

  void _setModified() {
    // A file left half written needs saving, whatever the text.
    _modified = _text.text != _savedText || _edit!.isInterrupted;
    _modified ? _unsaved.mark(this, _source.pathContext.basename(_edit!.path)) : _unsaved.clear(this);
  }

  // ---------------------------------------------------------------- saving

  static AppException _notConnected() => AppException(
    FailureKind.disconnected,
    'Not connected to the server.',
    hint: 'Your text is still here. Reconnect, then save again.',
  );

  Future<SaveWay?> _askWay(SaveHurdle hurdle) async {
    if (_ways[hurdle] case final way?) return way;
    if (!mounted) return null;
    final what = switch (hurdle) {
      SaveHurdle.hardLinked =>
        '"$_name" has more than one name (hard links). It has to be written in place, so that all of them '
            'show the new text.',
      SaveHurdle.folder => 'The folder does not let you replace files, so "$_name" has to be written in place.',
      SaveHurdle.ownership =>
        'A new version of "$_name" cannot be given the same owner, group and permissions. Writing in place keeps '
            'them; replacing makes you the owner.',
    };
    final way = await showAppDialog<SaveWay>(
      context,
      (ctx) => AppDialog(
        title: hurdle == SaveHurdle.ownership ? 'The owner cannot be kept' : 'Write in place?',
        icon: LucideIcons.triangleAlert,
        width: 480,
        actions: [
          OutlineButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
          if (hurdle == SaveHurdle.ownership)
            OutlineButton(onPressed: () => Navigator.of(ctx).pop(SaveWay.replace), child: const Text('Replace')),
          PrimaryButton(onPressed: () => Navigator.of(ctx).pop(SaveWay.inPlace), child: const Text('Write in place')),
        ],
        child: Text('$what\n\nIf writing in place stops half way, the file is left incomplete until you save again.')
            .small(),
      ),
    );
    if (way != null) _ways[hurdle] = way;
    return way;
  }

  /// The save under way, with the questions it asks.
  Future<bool>? _running;

  /// Saves; true once the file holds the text as it was when asked. One
  /// that is under way is not started again.
  Future<bool> _save() => _running ??= _saveNow().whenComplete(() => _running = null);

  Future<bool> _saveNow({EditConflict? replacing}) async =>
      !_modified || await _write((edit, source, bytes) => edit.save(source, bytes, ask: _askWay, replacing: replacing));

  /// Runs one way of saving at a time, and says and records how it went.
  Future<bool> _write(Future<bool> Function(TextFileEdit edit, FileSource source, Uint8List bytes) write) async {
    final edit = _edit;
    if (edit == null || _saving || !await _agreedToServer() || _saving) return false;
    final session = ref.read(sftpSessionProvider);
    final source = _reach(session);
    final text = _text.text;
    final bytes = edit.content.encode(text);
    // Kept, as the page and this editor may be gone when it ends.
    final recorder = ref.read(activityRecorderProvider);
    Future<void> record(ActivityOutcome outcome, String summary) async {
      // Which file and how it went, never what is in it.
      if (!_source.isRemote) return;
      await recorder.record(
        ActivityCategory.transfer,
        'edit',
        outcome: outcome,
        summary: summary,
        target: edit.path,
        connectionId: session.sshProfileId,
      );
    }

    final where = widget.where == null ? '' : ' on ${widget.where}';
    setState(() {
      _saving = true;
      _saveError = null;
    });
    EditConflict? conflict;
    var saved = false;
    try {
      if (source == null) throw _notConnected();
      saved = await write(edit, source, bytes);
      if (saved) unawaited(record(ActivityOutcome.success, 'Edited ${_basename(edit.path)}$where'));
    } on EditConflict catch (e) {
      conflict = e;
    } on Object catch (e) {
      final error = AppException.from(e);
      unawaited(record(ActivityOutcome.failure, 'Could not save ${_basename(edit.path)}$where: ${error.message}'));
      if (mounted) setState(() => _saveError = error);
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
          _setModified();
        });
      }
    }
    if (!mounted) return saved;
    if (saved) {
      setState(() {
        _savedOnce = true;
        _savedText = text;
        _setModified();
      });
      return true;
    }
    return conflict != null && await _resolve(conflict);
  }

  String _basename(String path) => printable(_source.pathContext.basename(path));

  Future<bool> _resolve(EditConflict conflict) async {
    final side = _source.isRemote ? 'on the server' : 'on this computer';
    final choice = await showAppDialog<_ConflictChoice>(
      context,
      (ctx) => AppDialog(
        title: conflict.isGone ? 'The file is no longer there' : 'The file changed $side',
        icon: LucideIcons.triangleAlert,
        width: 540,
        actions: [
          OutlineButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
          OutlineButton(onPressed: () => Navigator.of(ctx).pop(_ConflictChoice.saveAs), child: const Text('Save as…')),
          if (!conflict.isGone)
            OutlineButton(onPressed: () => Navigator.of(ctx).pop(_ConflictChoice.reload), child: const Text('Reload')),
          DestructiveButton(
            onPressed: () => Navigator.of(ctx).pop(_ConflictChoice.overwrite),
            child: Text(conflict.isGone ? 'Create it again' : 'Overwrite'),
          ),
        ],
        child: Text(
          conflict.isGone
              ? '"$_name" was deleted or renamed since you opened it.'
              : [
                  conflict.interrupted
                      ? 'The last save of "$_name" stopped half way, or somebody changed the file since.'
                      : 'Somebody or something changed "$_name" since you opened it.',
                  'Overwrite replaces that version with yours. Reload shows that version instead of yours.',
                ].join(' '),
        ).small(),
      ),
    );
    if (!mounted) return false;
    switch (choice) {
      case _ConflictChoice.overwrite:
        return _saveNow(replacing: conflict);
      case _ConflictChoice.reload:
        await _reload();
        return false;
      case _ConflictChoice.saveAs:
        return _saveAs();
      case null:
        return false;
    }
  }

  Future<void> _reload() async {
    final edit = _edit!;
    if (!await _agreedToServer()) return;
    final source = _reach(ref.read(sftpSessionProvider));
    setState(() => _saving = true);
    try {
      if (source == null) throw _notConnected();
      await edit.reload(source);
      if (mounted) _show(edit);
    } on Object catch (e) {
      if (mounted) setState(() => _saveError = AppException.from(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _saveAs() async {
    final edit = _edit;
    if (edit == null || _saving) return false;
    final ctx = _source.pathContext;
    final typed = await promptText(
      context,
      title: 'Save as',
      label: 'Name, in the same folder',
      initial: ctx.basename(edit.path),
    );
    final name = typed?.trim() ?? '';
    if (name.isEmpty || !mounted) return false;
    if (name == '.' || name == '..' || name.contains('/') || !_source.isRemote && ctx.basename(name) != name) {
      showError(context, AppException(FailureKind.validation, 'File names cannot contain path separators.'));
      return false;
    }
    return _write((edit, source, bytes) async {
      await edit.saveAs(source, ctx.join(ctx.dirname(edit.path), name), bytes);
      _ways.clear();
      return true;
    });
  }

  // --------------------------------------------------------------- closing

  bool _closing = false;

  Future<void> _close() async {
    if (_closing) return;
    _closing = true;
    try {
      await _askAndClose();
    } finally {
      _closing = false;
    }
  }

  Future<void> _askAndClose() async {
    if (_modified) {
      final save = await showAppDialog<bool>(
        context,
        (ctx) => AppDialog(
          title: 'Save changes to "$_name"?',
          width: 440,
          actions: [
            OutlineButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancel')),
            OutlineButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Don\'t save')),
            PrimaryButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Save')),
          ],
          child: Text(
            [
              'Your changes are lost if you do not save them.',
              if (_edit?.asideAt case final aside?)
                'The last save was cut off, and the old version may still be named "${printable(aside)}". Reconnect '
                    'before you close to have it put back.',
            ].join('\n\n'),
          ).small(),
        ),
      );
      if (save == null || !mounted) return;
      if (save) {
        // One that was started before has an older text.
        await _running;
        if (!mounted || _modified && !await _save()) return;
        // Typed while it was saved.
        if (!mounted || _modified) return;
      }
    }
    if (!_isOnTop) return;
    final session = ref.read(sftpSessionProvider);
    final source = _hasMoved(_serverOf(session)) ? null : _reach(session);
    if (source != null && !_saving) unawaited(_edit?.cleanUp(source));
    Navigator.of(context).pop(_savedOnce);
  }

  // ------------------------------------------------------------------ find

  void _openFind() {
    final selected = _text.selection.isValid ? _text.selection.textInside(_text.text) : '';
    setState(() => _finding = true);
    if (selected.isNotEmpty && !selected.contains('\n')) _query.text = selected;
    _query.selection = TextSelection(baseOffset: 0, extentOffset: _query.text.length);
    _search();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _queryFocus.requestFocus();
    });
  }

  void _closeFind() {
    setState(() {
      _finding = false;
      _matches = const [];
      _match = -1;
    });
    _text.highlight = null;
    _focus.requestFocus();
  }

  String _lastQuery = '';

  void _onQuery() {
    if (_query.text == _lastQuery) return;
    _lastQuery = _query.text;
    _search();
    if (_matches.isNotEmpty) _go(_nearest());
  }

  /// Finds the query again, whatever its letter case.
  void _search() {
    final query = _query.text;
    setState(() {
      _matches = query.isEmpty
          ? const []
          : [for (final m in RegExp(RegExp.escape(query), caseSensitive: false).allMatches(_text.text)) m.start];
      _match = _matches.indexOf(_text.highlight?.start ?? -1);
    });
    if (_match < 0) _text.highlight = null;
  }

  /// The first match at the cursor or after it, else the first of all.
  int _nearest() {
    final at = _text.selection.isValid ? _text.selection.start : 0;
    return math.max(0, _matches.indexWhere((m) => m >= at));
  }

  void _step(int by) {
    if (!_finding) return _openFind();
    if (_matches.isEmpty) return;
    _go(_match < 0 ? _nearest() : (_match + by) % _matches.length);
  }

  void _go(int index) {
    final start = _matches[index];
    final end = start + _query.text.length;
    setState(() => _match = index);
    _text
      ..highlight = TextRange(start: start, end: end)
      ..selection = TextSelection(baseOffset: start, extentOffset: end);
    WidgetsBinding.instance.addPostFrameCallback((_) => _field.currentState?.reveal(start));
  }

  // ---------------------------------------------------------------- layout

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final phone = Layout.isPhone(context);
    // Clear of the on-screen keyboard, the camera cutout and the system bars.
    final bars = MediaQuery.viewPaddingOf(context);
    final inset = bars.copyWith(bottom: math.max(MediaQuery.viewInsetsOf(context).bottom, bars.bottom));
    final session = ref.watch(sftpSessionProvider);
    final edit = _edit;
    Map<ShortcutActivator, VoidCallback> withCommand(LogicalKeyboardKey key, VoidCallback act) => {
      SingleActivator(key, control: true): act,
      SingleActivator(key, meta: true): act,
    };
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(context, phone: phone),
        if (edit != null) ...[
          _toolbar(context, phone: phone),
          ..._notices(edit, session),
          if (_finding) _findBar(context),
          Expanded(
            child: TextEditorField(
              key: _field,
              controller: _text,
              undoController: _undo,
              focusNode: _focus,
              wrap: _wrap ?? phone,
              label: 'Text of $_name',
            ),
          ),
          _status(context, edit),
        ] else
          Expanded(
            child: _loadError == null
                ? const LoadingState(label: 'Opening…')
                : SingleChildScrollView(
                    padding: const EdgeInsets.all(Space.lg),
                    child: ErrorPanel(
                      message: _loadError!.message,
                      hint: _loadError!.hint,
                      onRetry: () => unawaited(_load()),
                    ),
                  ),
          ),
      ],
    );
    return PopScope(
      // Always by way of _close, which tells the list what was saved.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // Behind the lock screen, which Back does not answer.
        unawaited(ref.read(appLockProvider).locked ? AndroidBridge.moveToBackground() : _close());
      },
      child: CallbackShortcuts(
        bindings: {
          ...withCommand(LogicalKeyboardKey.keyS, () => unawaited(_save())),
          ...withCommand(LogicalKeyboardKey.keyF, _openFind),
          const SingleActivator(LogicalKeyboardKey.f3): () => _step(1),
          const SingleActivator(LogicalKeyboardKey.f3, shift: true): () => _step(-1),
          const SingleActivator(LogicalKeyboardKey.escape): () => _finding ? _closeFind() : unawaited(_close()),
        },
        // Its own scope, under the shortcuts: they go on working when the button
        // that had the focus is gone (Reconnect).
        child: FocusScope(
          autofocus: true,
          child: phone
              ? ColoredBox(
                  color: theme.colorScheme.popover,
                  child: Padding(padding: inset, child: body),
                )
              : Padding(
                  padding: inset + const EdgeInsets.all(24),
                  child: Center(
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 1100),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.popover,
                        border: Border.all(color: theme.colorScheme.border),
                        borderRadius: BorderRadius.circular(theme.radiusXl),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 32,
                            offset: const Offset(0, 12),
                          ),
                        ],
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: body,
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context, {required bool phone}) => Padding(
    padding: EdgeInsets.fromLTRB(phone ? Space.md : Space.lg, Space.md, Space.sm, Space.xs),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(top: 2, right: Space.md),
          child: Icon(LucideIcons.filePen, size: 18),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TitleWithPills(
                title: Semantics(
                  header: true,
                  child: Text(_name, maxLines: 1, overflow: TextOverflow.ellipsis).semiBold(),
                ),
                pills: [if (_modified) const Pill(label: 'Modified', color: StatusColors.warning)],
              ),
              Text(
                [
                  printable(_edit?.path ?? widget.entry.path),
                  // A link is saved at what it points to.
                  if (_edit case final e? when e.target != e.path) 'link to ${printable(e.target)}',
                ].join(', '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontFamily: monoFont),
              ).xSmall().muted(),
            ],
          ),
        ),
        IconAction(icon: LucideIcons.x, tooltip: 'Close', onPressed: () => unawaited(_close())),
      ],
    ),
  );

  Widget _toolbar(BuildContext context, {required bool phone}) {
    final wrap = _wrap ?? phone;
    final key = PlatformInfo.isMacOS ? '⌘' : 'Ctrl+';
    return Padding(
      padding: EdgeInsets.fromLTRB(phone ? Space.xs : Space.md, 0, Space.md, Space.sm),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ValueListenableBuilder(
                  valueListenable: _undo,
                  builder: (_, history, _) => Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconAction(
                        icon: LucideIcons.undo2,
                        tooltip: 'Undo (${key}Z)',
                        onPressed: history.canUndo ? _undo.undo : null,
                      ),
                      IconAction(
                        icon: LucideIcons.redo2,
                        tooltip: 'Redo (${PlatformInfo.isMacOS ? '⇧⌘Z' : 'Ctrl+Shift+Z'})',
                        onPressed: history.canRedo ? _undo.redo : null,
                      ),
                    ],
                  ),
                ),
                IconAction(
                  icon: LucideIcons.search,
                  tooltip: _finding ? 'Close find' : 'Find (${key}F)',
                  color: _finding ? AppTheme.accentText(context) : null,
                  onPressed: () => _finding ? _closeFind() : _openFind(),
                ),
                IconAction(
                  icon: LucideIcons.wrapText,
                  tooltip: wrap ? 'Do not wrap long lines' : 'Wrap long lines',
                  color: wrap ? AppTheme.accentText(context) : null,
                  onPressed: () => setState(() => _wrap = !wrap),
                ),
                IconAction(
                  icon: LucideIcons.filePlus,
                  tooltip: 'Save as…',
                  onPressed: _saving ? null : () => unawaited(_saveAs()),
                ),
              ],
            ),
          ),
          PrimaryButton(
            size: ButtonSize.small,
            onPressed: _saving || !_modified ? null : () => unawaited(_save()),
            child: Text(_saving ? 'Saving…' : 'Save'),
          ),
        ],
      ),
    );
  }

  List<Widget> _notices(TextFileEdit edit, SftpSessionState session) {
    final large = _savedText.length > 256 * 1024;
    final notes = [
      if (edit.isReadOnly) 'This file is read-only. You can save your changes under another name.',
      if (edit.content.ending == LineEnding.mixed)
        'Some lines end with LF and some with CRLF. Lines you do not change keep theirs.',
      if (large) 'This is a large file, so typing may be slow.',
      if (_bidi.hasMatch(_savedText))
        'This file has invisible characters that change the direction of text, so it may read differently from what '
            'it says.',
    ];
    return [
      if (_reach(session) == null)
        _notice(
          NoticePanel(
            tone: NoticeTone.warning,
            message: 'Not connected. Your text is kept here.',
            hint: 'Reconnect to save it.',
            action: OutlineButton(
              size: ButtonSize.small,
              onPressed: session.connecting
                  ? null
                  : () => unawaited(ref.read(sftpSessionProvider.notifier).open(_source.cacheId)),
              child: Text(session.connecting ? 'Connecting…' : 'Reconnect'),
            ),
          ),
        ),
      // Out of date once connected again.
      if (_saveError case final e? when e.kind != FailureKind.disconnected || _reach(session) == null)
        _notice(ErrorPanel(message: 'Not saved: ${e.message}', hint: e.hint)),
      for (final n in notes) _notice(NoticePanel(message: n)),
    ];
  }

  static final _bidi = RegExp('[\u202a-\u202e\u2066-\u2069]');

  Widget _notice(Widget child) =>
      Padding(padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.sm), child: child);

  Widget _findBar(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.sm),
    child: Row(
      children: [
        Expanded(
          child: Semantics(
            label: 'Find in this file',
            child: TextField(
              controller: _query,
              focusNode: _queryFocus,
              placeholder: const Text('Find'),
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(fontSize: TypeScale.body),
              // Stays in the field, to go on to the next match.
              onEditingComplete: () {},
              onTapOutside: (_) {},
              onSubmitted: (_) => _step(HardwareKeyboard.instance.isShiftPressed ? -1 : 1),
            ),
          ),
        ),
        const SizedBox(width: Space.sm),
        Semantics(
          liveRegion: true,
          child: Text(
            _query.text.isEmpty
                ? ''
                : _matches.isEmpty
                ? 'Not found'
                : _match < 0
                ? plural(_matches.length, 'match', 'matches')
                : '${_match + 1} of ${_matches.length}',
          ).xSmall().muted(),
        ),
        IconAction(
          icon: LucideIcons.arrowUp,
          tooltip: 'Previous match (Shift+F3)',
          onPressed: _matches.isEmpty ? null : () => _step(-1),
        ),
        IconAction(
          icon: LucideIcons.arrowDown,
          tooltip: 'Next match (F3)',
          onPressed: _matches.isEmpty ? null : () => _step(1),
        ),
        IconAction(icon: LucideIcons.x, tooltip: 'Close find', onPressed: _closeFind),
      ],
    ),
  );

  Widget _status(BuildContext context, TextFileEdit edit) => Container(
    padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: Theme.of(context).colorScheme.border)),
    ),
    child: Wrap(
      spacing: Space.lg,
      children: [
        ListenableBuilder(
          listenable: _text,
          builder: (_, _) {
            final (line, column) = _text.position;
            return Text('Line $line, column $column').xSmall().muted();
          },
        ),
        Text(edit.content.hasBom ? 'UTF-8 with BOM' : 'UTF-8').xSmall().muted(),
        Text(edit.content.ending.label).xSmall().muted(),
        if (!Layout.isTouch(context)) const Text('Tab types a tab, Shift+Tab leaves the text').xSmall().muted(),
      ],
    ),
  );
}
