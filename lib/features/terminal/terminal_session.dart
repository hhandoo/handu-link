import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:logging/logging.dart';
import 'package:xterm2/xterm.dart';

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../core/platform/user_activity.dart';
import '../../domain/protocols/reconnect_policy.dart';
import '../ssh/connection_manager.dart';
import '../ssh/ssh_connection.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_interaction.dart';
import '../ssh/ssh_target.dart';
import 'backends/serial/serial_port.dart';
import 'backends/ssh_shell_backend.dart';
import 'backends/terminal_backend.dart';
import 'history/command_capture.dart';
import 'mark_mode.dart';
import 'session_origin.dart';
import 'session_overrides.dart';

final _log = Logger('terminal');

enum TerminalStatus { connecting, connected, exited, disconnected, failed }

/// The xterm [Terminal] of a session, with what the remote program may do
/// limited, since any output can carry the requests, a file shown with `cat`
/// included:
/// * it may set the clipboard only while [canSetClipboard] says so, and
///   never read it. Its requests all go through [onClipboardStore], which
///   cannot be replaced: [TerminalView] would otherwise install a handler
///   that sets the clipboard whenever the view has focus. The iTerm2 and
///   kitty clipboard protocols are off; OSC 52 is the one programs use.
/// * it is never told the window title (CSI 21 t). A program could set the
///   title to a command and have the terminal type it back to the shell.
class SessionTerminal extends Terminal {
  SessionTerminal({super.maxLines}) : super(allowITerm2ClipboardCapture: false, allowKittyClipboard: false);

  /// Asked at each request to set the clipboard; false drops the request.
  bool Function() canSetClipboard = _never;

  static bool _never() => false;

  @override
  void Function(String selector, String text)? get onClipboardStore => _setClipboard;

  @override
  set onClipboardStore(void Function(String selector, String text)? _) {}

  @override
  FutureOr<String?> Function(String selector)? get onClipboardQuery => null;

  @override
  set onClipboardQuery(FutureOr<String?> Function(String selector)? _) {}

  /// Offered what the key bar and the on-screen keyboard type (a real
  /// keyboard's keys are decided by the view); true keeps it from the shell.
  bool Function(TerminalKey key, {required bool word, String? text}) takesKey = _takesNone;

  static bool _takesNone(TerminalKey key, {required bool word, String? text}) => false;

  @override
  bool keyInput(
    TerminalKey key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
    bool superKey = false,
    bool capsLock = false,
    bool numLock = false,
    TerminalKeyEventType type = TerminalKeyEventType.press,
    String? text,
  }) =>
      takesKey(key, word: ctrl || alt, text: text) ||
      super.keyInput(
        key,
        shift: shift,
        alt: alt,
        ctrl: ctrl,
        superKey: superKey,
        capsLock: capsLock,
        numLock: numLock,
        type: type,
        text: text,
      );

  @override
  void textInput(String text) {
    if (!takesKey(TerminalKey.none, word: false, text: text)) super.textInput(text);
  }

  void _setClipboard(String selector, String text) {
    if (!canSetClipboard()) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
  }

  /// What the view types here, on-screen keyboards included; replies to the
  /// remote program do not come this way.
  @override
  void textInput(String text) {
    UserActivity.instance.typed();
    super.textInput(text);
  }

  @override
  bool keyInput(
    TerminalKey key, {
    bool shift = false,
    bool alt = false,
    bool ctrl = false,
    bool superKey = false,
    bool capsLock = false,
    bool numLock = false,
    TerminalKeyEventType type = TerminalKeyEventType.press,
    String? text,
  }) {
    UserActivity.instance.typed();
    return super.keyInput(
      key,
      shift: shift,
      alt: alt,
      ctrl: ctrl,
      superKey: superKey,
      capsLock: capsLock,
      numLock: numLock,
      type: type,
      text: text,
    );
  }

  @override
  void reportTitle() => onOutput?.call('\x1b]l\x1b\\');
}

/// Makes the backend for one connection attempt of a session. [reuse] is an
/// SSH connection a split pane may share; other backends ignore it.
typedef TerminalBackendFactory = TerminalBackend Function(SshConnection? reuse);

/// Bridges one xterm [Terminal] to one [TerminalBackend]: an SSH shell, or
/// a Telnet line or serial port.
///
/// Lives outside the widget tree so tabs, splits and re-layouts never tear
/// down a session. The widget only renders [terminal] and forwards focus.
///
/// Data path: keyboard → xterm `onOutput` → backend; backend output →
/// `terminal.write`. The screen size follows the view: xterm `onResize` →
/// [TerminalBackend.resize]. The session keeps the screen, the clipboard
/// rules, sticky keys, reconnecting and the status; each connection attempt
/// gets a new backend from [newBackend].
class TerminalSession extends ChangeNotifier {
  /// A shell on the SSH server [target].
  TerminalSession({
    required String id,
    required SshTarget target,
    required ConnectionManager manager,
    required SshInteraction interaction,
    int scrollback = 10000,
    int autoReconnectAttempts = 0,
    bool Function()? programsCanSetClipboard,
  }) : this.withBackend(
         id: id,
         origin: SshOrigin(target),
         newBackend: (reuse) =>
             SshShellBackend(target: target, manager: manager, interaction: interaction, reuse: reuse),
         scrollback: scrollback,
         autoReconnectAttempts: autoReconnectAttempts,
         programsCanSetClipboard: programsCanSetClipboard,
       );

  /// A session to [origin] through backends made by [newBackend].
  TerminalSession.withBackend({
    required this.id,
    required this.origin,
    required this.newBackend,
    int scrollback = 10000,
    this.autoReconnectAttempts = 0,
    bool Function()? programsCanSetClipboard,
  }) : terminal = SessionTerminal(maxLines: scrollback),
       // Without drag and move, a program that asked for the mouse (tmux, vim,
       // htop) hears presses but never a drag.
       controller = TerminalController(
         pointerInputs: const PointerInputs({
           PointerInput.tap,
           PointerInput.scroll,
           PointerInput.drag,
           PointerInput.move,
         }),
       ) {
    title = origin.label;
    // Made now, so it hears the shell's first prompt marks.
    capture = CommandCapture(terminal);
    // Like TerminalView's own handler: only the terminal the user is in.
    terminal.canSetClipboard = () => !_disposed && hasFocus && (programsCanSetClipboard?.call() ?? false);
    terminal.onTitleChange = (t) {
      if (t.trim().isNotEmpty) {
        remoteTitle = t;
        notifyListeners();
      }
    };
    terminal.onBell = () => onBell?.call();
    terminal.takesKey = (key, {required word, text}) => markMode.type(key, word: word, text: text);
    terminal.onOutput = (data) => _sendToRemote(_applySticky(data));
    terminal.onResize = (w, h, pw, ph) {
      // Dragging the window's edge, the sidebar sliding and the Android
      // keyboard resize the view over many frames. Tell the server the final
      // size once instead of making it redraw the screen for each.
      _resizeTimer?.cancel();
      _resizeTimer = Timer(const Duration(milliseconds: 120), () => _backend?.resize(w, h, pw, ph));
      _size = (w, h);
      // Resizing happens during layout, when widgets may not be rebuilt.
      scheduleMicrotask(() {
        if (!_disposed) notifyListeners();
      });
    };
  }

  final String id;

  /// Where this session goes. Fixed for its life; reconnecting goes to the
  /// same place.
  final SessionOrigin origin;

  /// Makes the backend of each connection attempt.
  final TerminalBackendFactory newBackend;
  final SessionTerminal terminal;
  final TerminalController controller;
  final int autoReconnectAttempts;
  late final _reconnectPolicy = ReconnectPolicy(maxAttempts: autoReconnectAttempts);

  /// Follows the command line typed at the shell prompt. It records
  /// nothing until a feature (command history) sets its `onCommand`.
  late final CommandCapture capture;

  /// Drops what Find highlighted; harmless once the session is closed.
  void clearSearchHighlights() {
    if (!_disposed) controller.clearSearchHighlights();
  }

  /// Selecting text with the keyboard.
  late final markMode = TerminalMarkMode(terminal, controller);

  late String title;
  String? remoteTitle;
  TerminalStatus status = TerminalStatus.connecting;
  String? statusMessage;
  AppException? error;
  VoidCallback? onBell;

  /// Whether a view of this session has the keyboard focus. Set by the view.
  bool hasFocus = false;

  /// Ctrl and Alt held by the touch key bar. They apply to the next key and
  /// are then released, like sticky keys.
  final stickyCtrl = ValueNotifier(false);
  final stickyAlt = ValueNotifier(false);

  TerminalBackend? _backend;
  StreamSubscription<String>? _output;
  ConnectCancellation? _cancellation;
  (int, int) _size = (80, 24);
  bool _disposed = false;
  bool _userClosed = false;
  int _reconnectAttempt = 0;

  /// Counts connection attempts, so one that was replaced stays silent.
  int _attempt = 0;
  Timer? _stableTimer;

  /// How long a connection must last before the retries count from one
  /// again. Without it a server that accepts and drops at once would be
  /// retried for ever, every two seconds.
  static const stableAfter = Duration(seconds: 30);
  Timer? _reconnectTimer;
  Timer? _resizeTimer;

  (int, int) get size => _size;
  String get displayTitle => remoteTitle ?? title;

  /// The SSH server of an SSH session; null for Telnet and serial.
  SshTarget? get target => switch (origin) {
    SshOrigin(:final target) => target,
    EndpointOrigin() => null,
  };

  /// The SSH connection the shell runs on, from the moment the shell holds
  /// a share of it until it ends. Null for other sessions.
  SshConnection? get connection => switch (_backend) {
    final SshShellBackend b => b.connection,
    _ => null,
  };

  /// Whether a split pane or a second tab can open next to this session.
  bool get canSplit => origin.splitStrategy != SplitStrategy.none;

  /// Why [canSplit] is false, for the disabled buttons.
  String? get splitBlockedReason =>
      canSplit ? null : 'A serial port takes one session at a time, so this pane cannot be split or duplicated.';

  /// DTR, RTS and break of a serial port while it is open; null otherwise.
  SerialControls? get serialControls => switch (_backend) {
    final SerialControls c when status == TerminalStatus.connected => c,
    _ => null,
  };

  /// Redraws what shows this session, after a change it does not hear of
  /// itself (a serial control line set from the toolbar).
  void refresh() {
    if (!_disposed) notifyListeners();
  }

  /// True for a restored pane that waits for the user to press Connect.
  bool awaitingConnect = false;

  /// Shows the pane without connecting: the user presses Connect.
  void waitForConnect() {
    if (_disposed) return;
    awaitingConnect = true;
    _writeSecurityNote();
    terminal.write('\x1b[2m${_stamp()} Not connected. Press Connect to open ${origin.address}.\x1b[0m\r\n');
    _setStatus(TerminalStatus.exited, 'Not connected');
  }

  bool _securityNoteShown = false;

  /// The unencrypted warning, once, as the first line of the terminal.
  void _writeSecurityNote() {
    final note = origin.securityNote;
    if (note == null || _securityNoteShown) return;
    _securityNoteShown = true;
    terminal.write('\x1b[33m⚠ $note\x1b[0m\r\n');
  }

  /// Connects (or reuses [reuse], for an SSH session) and opens the shell.
  Future<void> start({SshConnection? reuse}) async {
    if (_disposed) return;
    _cancelReconnect();
    awaitingConnect = false;
    _writeSecurityNote();
    _setStatus(TerminalStatus.connecting, 'Connecting to ${origin.address}…');
    terminal.write('\x1b[2m${_stamp()} Connecting to ${origin.address}…\x1b[0m\r\n');
    error = null;
    final attempt = ++_attempt;
    // An attempt still going (a question about its password, a slow server)
    // is given up, not left to finish unseen.
    _cancellation?.cancel();
    final cancellation = _cancellation = ConnectCancellation();
    _stableTimer?.cancel();
    // A second start replaces the backend rather than leaving it open.
    final previous = _backend;
    if (previous != null) {
      unawaited(_cancelOutput());
      unawaited(previous.close());
    }
    final backend = newBackend(reuse);
    assert(backend.encrypted == origin.encrypted, 'the origin tells the UI whether a session is encrypted');
    _backend = backend;
    try {
      await backend.open(
        size: () =>
            (terminal.viewWidth > 0 ? terminal.viewWidth : 80, terminal.viewHeight > 0 ? terminal.viewHeight : 24),
        cancel: cancellation,
        onProgress: (m) {
          if (attempt == _attempt && !_userClosed) _setStatus(TerminalStatus.connecting, m);
        },
        // The session carries on, as ssh(1) does; the refusal is shown.
        onNotice: (message) => terminal.write('\x1b[33m${_stamp()} $message\x1b[0m\r\n'),
      );
      // Closed (or reconnected) while opening: let go of what it opened.
      if (_disposed || _userClosed || !identical(_backend, backend)) {
        await backend.close();
        return;
      }
      _attach(backend);
      _stableTimer = Timer(stableAfter, () => _reconnectAttempt = 0);
      _setStatus(TerminalStatus.connected, null);
      final startup = origin.startupCommand.trim();
      if (startup.isNotEmpty) backend.write('$startup\n');
    } on AppException catch (e) {
      if (attempt == _attempt) _fail(e);
    } on Object catch (e) {
      if (attempt == _attempt) _fail(AppException.from(e));
    }
  }

  void _attach(TerminalBackend backend) {
    _output = backend.output.listen(terminal.write);
    backend.done.then((end) => _onBackendDone(backend, end)).ignore();
  }

  Future<void> _onBackendDone(TerminalBackend backend, SessionEnd end) async {
    if (!identical(_backend, backend) || _disposed) return;
    _backend = null;
    await _cancelOutput();
    if (_userClosed || _disposed || _backend != null) return;
    _stableTimer?.cancel();
    _resetScreenModes();

    switch (end) {
      case Lost(:final failure):
        terminal.write('\r\n\x1b[31m${_stamp()} ${failure.message}\x1b[0m\r\n');
        error = failure;
        _setStatus(TerminalStatus.disconnected, failure.message);
        _scheduleReconnect();
      case Exited(:final detail):
        terminal.write('\r\n\x1b[2m${_stamp()} Session $detail.\x1b[0m\r\n');
        _setStatus(TerminalStatus.exited, 'Session $detail');
    }
  }

  /// Undoes what the program that was running set up on the screen: vim and
  /// tmux had no chance to do it when the connection dropped. Without this
  /// the next shell starts on the alternate screen, gets mouse reports as
  /// text and arrow keys in the wrong form. The scrollback stays.
  void _resetScreenModes() {
    capture.shellEnded();
    // Ends a sequence that was cut off half way, then leaves the alternate
    // screen; a soft reset covers neither.
    terminal.write('\x1b\\');
    if (terminal.isUsingAltBuffer) terminal.write('\x1b[?1049l');
    terminal.softReset();
    releaseSticky();
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    // The waits double from 2 s up to a minute, with a little jitter so
    // tabs that dropped together do not all reconnect at the same moment.
    final delay = _reconnectPolicy.delayBefore(_reconnectAttempt + 1);
    if (delay == null) return;
    _reconnectAttempt++;
    final seconds = (delay.inMilliseconds / 1000).round();
    terminal.write(
      '\x1b[2mReconnecting in ${seconds}s (attempt $_reconnectAttempt of $autoReconnectAttempts)…\x1b[0m\r\n',
    );
    // Set first: listeners look at [isReconnecting].
    _reconnectTimer = Timer(delay, () => start());
    _setStatus(TerminalStatus.disconnected, 'Reconnecting in ${seconds}s…');
  }

  void _cancelReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  void _fail(AppException e) {
    if (_disposed) return;
    error = e;
    // The shell could not be opened on a live connection: give up our share.
    final backend = _backend;
    _backend = null;
    if (backend != null) unawaited(backend.close());
    if (e.kind == FailureKind.cancelled) {
      terminal.write('\x1b[2mCancelled.\x1b[0m\r\n');
      _setStatus(TerminalStatus.failed, e.message);
      return;
    }
    terminal.write('\x1b[31m${_stamp()} ${e.message}\x1b[0m\r\n');
    if (e.hint != null) terminal.write('\x1b[2m${e.hint}\x1b[0m\r\n');
    _log.warn('Terminal session failed', error: e.message, context: {'host': origin.logHost, 'kind': e.kind.name});
    _setStatus(TerminalStatus.failed, e.message);
    if (e.isRetryable && _reconnectAttempt > 0) _scheduleReconnect();
  }

  /// Manual reconnect from the UI: keeps the scrollback.
  Future<void> reconnect() async {
    if (_disposed) return;
    _reconnectAttempt = 0;
    _userClosed = false;
    final attempt = ++_attempt;
    _cancelReconnect();
    _cancellation?.cancel();
    await _closeShell();
    // Closed, or reconnected again, while the old shell was ending.
    if (_disposed || _userClosed || attempt != _attempt) return;
    _resetScreenModes();
    terminal.write('\r\n');
    await start();
  }

  /// Turns a typed letter into Ctrl/Alt + letter. On-screen keyboards send
  /// text, not keys, so this happens on the way out.
  String _applySticky(String data) {
    if (!stickyCtrl.value && !stickyAlt.value) return data;
    // Longer data is a reply from the terminal or a paste, not a key.
    if (data.runes.length != 1) return data;
    var out = data;
    if (stickyCtrl.value) out = controlCharacter(data) ?? data;
    if (stickyAlt.value) out = '\x1b$out';
    releaseSticky();
    return out;
  }

  void releaseSticky() {
    stickyCtrl.value = false;
    stickyAlt.value = false;
  }

  /// `c` → Ctrl+C (0x03). Null when the key has no control character.
  static String? controlCharacter(String key) {
    if (key == ' ' || key == '@' || key == '2') return '\x00';
    if (key == '?' || key == '8') return '\x7f';
    if (key == '/' || key == '-') return '\x1f';
    final code = key.toUpperCase().codeUnitAt(0);
    // A–Z [ \ ] ^ _
    return code >= 0x41 && code <= 0x5f ? String.fromCharCode(code & 0x1f) : null;
  }

  /// Presses a key that has no character, with any held Ctrl or Alt.
  void pressKey(TerminalKey key) {
    final ctrl = stickyCtrl.value;
    final alt = stickyAlt.value;
    releaseSticky();
    terminal.keyInput(key, ctrl: ctrl, alt: alt);
  }

  /// True while a dropped connection is about to be retried.
  bool get isReconnecting => _reconnectTimer?.isActive ?? false;

  void _sendToRemote(String data) {
    final backend = _backend;
    if (backend == null) return;
    capture.userInput(data);
    backend.write(data);
    for (final listener in List.of(_inputListeners)) {
      listener(data);
    }
  }

  final _inputListeners = <void Function(String data)>[];

  /// Hears everything sent to the other end that the user typed, pasted or
  /// inserted, after it is sent (autocomplete follows the typing with it).
  void addInputListener(void Function(String data) listener) => _inputListeners.add(listener);

  void removeInputListener(void Function(String data) listener) => _inputListeners.remove(listener);

  /// Sends text as if typed (used by snippets). Uses bracketed paste when
  /// the remote application enabled it, so editors do not auto-indent.
  void sendText(String text, {bool paste = false}) {
    if (paste) {
      terminal.paste(text);
    } else {
      _sendToRemote(text);
    }
  }

  /// Clears the screen and the scrollback but keeps the prompt and what is
  /// typed after it, moved to the top: the shell does not know the screen
  /// was cleared and goes on writing where its cursor is. While a
  /// full-screen program runs only the scrollback behind it is cleared, as
  /// the program would not redraw its screen.
  void clear() {
    final buffer = terminal.mainBuffer;
    if (!terminal.isUsingAltBuffer) {
      var top = buffer.absoluteCursorY;
      while (top > buffer.scrollBack && buffer.lines[top].isWrapped) {
        top--;
      }
      // A prompt of several lines stays whole when the shell marks it.
      if (terminal.semanticPromptState.content != TerminalSemanticPromptContent.output) {
        final prompt = terminal.semanticPromptLineBefore(buffer.absoluteCursorY + 1);
        if (prompt != null && prompt >= buffer.scrollBack && prompt < top) top = prompt;
      }
      final rows = top - buffer.scrollBack;
      if (rows > 0 && buffer.marginTop == 0 && buffer.marginBottom == buffer.viewHeight - 1) {
        buffer.scrollUp(rows);
        buffer.moveCursorY(-rows);
      }
    }
    buffer.clearScrollback();
    controller.clearSelection();
    terminal.notifyListeners();
    notifyListeners();
  }

  /// What this session shows differently from its terminal profile.
  SessionOverrides get overrides => _overrides;
  SessionOverrides _overrides = SessionOverrides.none;

  set overrides(SessionOverrides value) {
    if (_disposed || value == _overrides) return;
    _overrides = value;
    notifyListeners();
  }

  /// How many lines the scrollback keeps. Fewer lines drop the oldest.
  int get scrollback => terminal.mainBuffer.lines.maxLength;

  set scrollback(int lines) {
    if (_disposed) return;
    // The screen itself is part of the same list.
    final length = math.max(lines, terminal.viewHeight);
    if (length == scrollback) return;
    terminal.mainBuffer.lines.maxLength = length;
    controller.clearSelection();
    terminal.notifyListeners();
  }

  /// Ends the backend: the shell closes and its connection is let go of.
  Future<void> _closeShell() async {
    _stableTimer?.cancel();
    final backend = _backend;
    _backend = null;
    await _cancelOutput();
    await backend?.close();
  }

  Future<void> _cancelOutput() async {
    final cancelled = _output?.cancel();
    _output = null;
    await cancelled;
  }

  void _setStatus(TerminalStatus s, String? message) {
    status = s;
    statusMessage = message;
    if (!_disposed) notifyListeners();
  }

  static String _stamp() {
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '[${two(t.hour)}:${two(t.minute)}:${two(t.second)}]';
  }

  /// Closes the shell and the connection but keeps the pane and its
  /// scrollback, so the user can read the output and reconnect later.
  Future<void> disconnect() async {
    if (_disposed) return;
    final wasLive = status == TerminalStatus.connected || status == TerminalStatus.connecting || isReconnecting;
    _userClosed = true;
    // An attempt still going may fail after this; it must not say so, or
    // plan another one.
    _attempt++;
    _cancelReconnect();
    _cancellation?.cancel();
    await _closeShell();
    if (_disposed || !wasLive) return;
    _resetScreenModes();
    terminal.write('\r\n\x1b[2m${_stamp()} Disconnected.\x1b[0m\r\n');
    _setStatus(TerminalStatus.exited, 'Disconnected');
  }

  /// Ends the session and releases the connection.
  Future<void> close() async {
    _userClosed = true;
    _cancelReconnect();
    _cancellation?.cancel();
    await _closeShell();
  }

  int _views = 0;
  bool _disposeWhenUnused = false;

  /// A terminal view on screen uses this session; it is not disposed while
  /// one is mounted, even off screen.
  void attachView() => _views++;

  void detachView() {
    _views--;
    // After the view's own subtree has let go of the controller.
    if (_views <= 0 && _disposeWhenUnused) scheduleMicrotask(dispose);
  }

  /// Disposes now if no view shows this session, otherwise once the last one
  /// is gone. A hidden page may keep a closed pane mounted for a while.
  void disposeWhenUnused() {
    if (_views <= 0) {
      dispose();
    } else {
      _disposeWhenUnused = true;
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    unawaited(close());
    _disposed = true;
    _resizeTimer?.cancel();
    _inputListeners.clear();
    capture.dispose();
    markMode.dispose();
    controller.dispose();
    stickyCtrl.dispose();
    stickyAlt.dispose();
    super.dispose();
  }
}
