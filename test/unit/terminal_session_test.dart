import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/features/ssh/ssh_connector.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/features/terminal/backends/terminal_backend.dart';
import 'package:handu_link/features/terminal/session_origin.dart';
import 'package:handu_link/features/terminal/terminal_session.dart';
import 'package:xterm2/xterm.dart';

import '../support/fake_terminal.dart';

/// A backend whose [open] ends when the test says so, and which only says it
/// was cancelled when its token is.
class _SlowBackend extends FakeBackend {
  _SlowBackend() : super(encrypted: true);
  final ready = Completer<void>();
  ConnectCancellation? token;

  @override
  Future<void> open({
    required (int columns, int rows) Function() size,
    ConnectProgress? onProgress,
    ConnectCancellation? cancel,
    void Function(String message)? onNotice,
  }) async {
    token = cancel;
    await ready.future;
    if (cancel?.isCancelled ?? false) throw AppException(FailureKind.cancelled, 'Cancelled.');
    await super.open(size: size, onProgress: onProgress, cancel: cancel);
  }
}

/// Fails like a server that cannot be reached, whatever its token says.
class _FailingLate extends _SlowBackend {
  @override
  Future<void> open({
    required (int columns, int rows) Function() size,
    ConnectProgress? onProgress,
    ConnectCancellation? cancel,
    void Function(String message)? onNotice,
  }) async {
    await ready.future;
    throw AppException(FailureKind.disconnected, 'No route to host.');
  }
}

final _lost = Lost(AppException(FailureKind.disconnected, 'Connection lost.'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<FakeBackend> backends;

  TerminalSession session({FakeBackend Function()? make, int attempts = 0}) => TerminalSession.withBackend(
    id: 's',
    origin: const SshOrigin(SshTarget(label: 'web', host: 'web.lan', username: 'u')),
    newBackend: (_) {
      final b = make?.call() ?? FakeBackend(encrypted: true);
      backends.add(b);
      return b;
    },
    autoReconnectAttempts: attempts,
  );

  setUp(() => backends = []);

  String screen(TerminalSession s) => s.terminal.buffer.getText();

  group('after the connection drops', () {
    test('the modes of the program that ran are undone and the output stays', () async {
      final s = session();
      addTearDown(s.dispose);
      await s.start();
      backends.last.print('before vim\r\n');
      // What vim and tmux turn on: alternate screen, application cursor
      // keys and keypad, mouse, focus reports, bracketed paste, hidden
      // cursor, a scrolling region.
      backends.last.print('\x1b[?1049h\x1b[?1h\x1b=\x1b[?1002h\x1b[?1006h\x1b[?1004h\x1b[?2004h\x1b[?25l\x1b[2;10r');
      await pumpEventQueue();
      expect(s.terminal.isUsingAltBuffer, isTrue);
      expect(s.terminal.mouseMode, isNot(MouseMode.none));

      backends.last.end(_lost);
      await pumpEventQueue();
      expect(s.terminal.isUsingAltBuffer, isFalse);
      expect(s.terminal.mouseMode, MouseMode.none);
      expect(s.terminal.cursorKeysMode, isFalse);
      expect(s.terminal.appKeypadMode, isFalse);
      expect(s.terminal.reportFocusMode, isFalse);
      expect(s.terminal.bracketedPasteMode, isFalse);
      expect(s.terminal.cursorVisibleMode, isTrue);
      expect(screen(s), allOf(contains('before vim'), contains('Connection lost.')));
      // The arrow key is the plain one again for the next shell.
      await s.reconnect();
      s.terminal.keyInput(TerminalKey.arrowUp);
      expect(backends.last.sent.toString(), '\x1b[A');
    });

    test('an escape sequence cut off half way does not swallow the message', () async {
      final s = session();
      addTearDown(s.dispose);
      await s.start();
      backends.last.print('\x1b]0;half a title');
      await pumpEventQueue();
      backends.last.end(_lost);
      await pumpEventQueue();
      expect(screen(s), contains('Connection lost.'));
    });

    test('Disconnect and Reconnect undo the modes too', () async {
      final s = session();
      addTearDown(s.dispose);
      await s.start();
      backends.last.print('\x1b[?1049h\x1b[?1000h');
      await pumpEventQueue();
      await s.disconnect();
      expect(s.terminal.isUsingAltBuffer, isFalse);
      expect(s.terminal.mouseMode, MouseMode.none);
      await s.reconnect();
      backends.last.print('\x1b[?1049h\x1b[?1000h');
      await pumpEventQueue();
      await s.reconnect();
      expect(s.terminal.isUsingAltBuffer, isFalse);
      expect(s.terminal.mouseMode, MouseMode.none);
    });

    for (final marks in [true, false]) {
      test('what the app says about it is not output of the command (${marks ? 'shell marks' : 'prompt'})', () async {
        final s = session();
        addTearDown(s.dispose);
        final prompt = marks ? '\x1b]133;A\x07web:~\$ \x1b]133;B\x07' : r'web:~$ ';
        await s.start();
        backends.last.print(prompt);
        await pumpEventQueue();
        s.sendText('make');
        backends.last.print('make');
        await pumpEventQueue();
        s.sendText('\r');
        backends.last.print('\r\n${marks ? '\x1b]133;C\x07' : ''}step 1\r\n');
        await pumpEventQueue();
        backends.last.end(_lost);
        await pumpEventQueue();
        await s.reconnect();
        backends.last.print('Welcome\r\n$prompt');
        await pumpEventQueue();
        expect(s.capture.lastOutput, isNull);
      });
    }

    test('held Ctrl of the key bar is let go', () async {
      final s = session();
      addTearDown(s.dispose);
      await s.start();
      s.stickyCtrl.value = true;
      backends.last.end(_lost);
      await pumpEventQueue();
      expect(s.stickyCtrl.value, isFalse);
    });
  });

  group('reconnecting', () {
    // Cancelling a stream ends on the real event loop, which fake time does
    // not run.
    Future<void> settle(WidgetTester tester) async {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }

    testWidgets('a server that accepts and drops at once is not retried for ever', (tester) async {
      final s = session(attempts: 3);
      unawaited(s.start());
      await settle(tester);
      for (var i = 0; i < 20; i++) {
        if (s.status == TerminalStatus.connected) backends.last.end(_lost);
        await settle(tester);
        await tester.pump(const Duration(seconds: 15));
        await settle(tester);
      }
      expect(backends, hasLength(4), reason: 'the first connection and three attempts');
      expect(screen(s), contains('attempt 3 of 3'));
      s.dispose();
    });

    testWidgets('a connection that lasted counts from one again', (tester) async {
      final s = session(attempts: 3);
      unawaited(s.start());
      await settle(tester);
      for (var i = 0; i < 5; i++) {
        await tester.pump(TerminalSession.stableAfter);
        expect(s.status, TerminalStatus.connected);
        backends.last.end(_lost);
        await settle(tester);
        expect(s.isReconnecting, isTrue, reason: 'drop ${i + 1}');
        await tester.pump(const Duration(seconds: 10));
        await settle(tester);
      }
      expect(screen(s), isNot(contains('attempt 2 of 3')));
      s.dispose();
    });

    test('Reconnect while connecting gives the first attempt up, silently', () async {
      final s = session(make: _SlowBackend.new);
      addTearDown(s.dispose);
      unawaited(s.start());
      await pumpEventQueue();
      final first = backends.single as _SlowBackend;
      final again = s.reconnect();
      await pumpEventQueue();
      expect(first.token!.isCancelled, isTrue);
      expect(first.closed, isTrue);
      expect(backends, hasLength(2));
      first.ready.complete();
      (backends.last as _SlowBackend).ready.complete();
      await again;
      await pumpEventQueue();
      expect(s.status, TerminalStatus.connected);
      expect(screen(s), isNot(contains('Cancelled.')));
    });

    test('Disconnect during a retry ends it, even when the attempt then fails', () async {
      _SlowBackend? retry;
      final s = session(
        attempts: 3,
        make: () => backends.isEmpty ? FakeBackend(encrypted: true) : (retry = _FailingLate()),
      );
      addTearDown(s.dispose);
      await s.start();
      backends.last.end(_lost);
      await pumpEventQueue();
      expect(s.isReconnecting, isTrue);
      unawaited(s.start());
      await pumpEventQueue();
      await s.disconnect();
      retry!.ready.complete();
      await pumpEventQueue();
      expect(s.isReconnecting, isFalse);
      expect(s.status, TerminalStatus.exited);
      expect(s.statusMessage, 'Disconnected');
    });

    test('closing the session while it reconnects opens nothing', () async {
      final s = session();
      await s.start();
      final again = s.reconnect();
      final closing = s.close();
      await again;
      await closing;
      expect(backends, hasLength(1));
      s.dispose();
    });

    test('a backend that opened after the session was closed is closed again', () async {
      final s = session(make: _SlowBackend.new);
      unawaited(s.start());
      await pumpEventQueue();
      final b = backends.single as _SlowBackend;
      s.dispose();
      b.closed = false;
      b.token = null;
      b.ready.complete();
      await pumpEventQueue();
      expect(b.closed, isTrue);
    });
  });

  group('Clear', () {
    Future<TerminalSession> filled(String after) async {
      final s = session();
      await s.start();
      s.terminal.resize(20, 6);
      for (var i = 0; i < 30; i++) {
        backends.last.print('line $i\r\n');
      }
      backends.last.print(after);
      await pumpEventQueue();
      return s;
    }

    test('keeps the prompt and the command being typed, at the top, with the cursor in place', () async {
      final s = await filled(r'u@web:~$ make te');
      addTearDown(s.dispose);
      s.clear();
      final b = s.terminal.buffer;
      expect(screen(s).trimRight(), r'u@web:~$ make te');
      expect((b.cursorX, b.cursorY), (16, 0));
      expect(b.height, s.terminal.viewHeight, reason: 'the scrollback is gone');
      // The shell goes on where it thinks the cursor is.
      backends.last.print('st\r\nok\r\n');
      await pumpEventQueue();
      expect(screen(s).trimRight(), startsWith('u@web:~\$ make test\nok'));
    });

    test('keeps every row of a command that wrapped', () async {
      final s = await filled(r'u@web:~$ echo 0123456789 0123456789');
      addTearDown(s.dispose);
      s.clear();
      expect(screen(s).trimRight(), r'u@web:~$ echo 0123456789 0123456789');
      expect(s.terminal.buffer.cursorY, 1);
    });

    test('keeps a prompt of two lines whole when the shell marks it', () async {
      final s = await filled('\x1b]133;A\x07~/project main\r\n> \x1b]133;B\x07ls');
      addTearDown(s.dispose);
      s.clear();
      expect(screen(s).trimRight(), '~/project main\n> ls');
    });

    test('leaves the screen of a full-screen program alone', () async {
      final s = await filled('\x1b[?1049h\x1b[H~ vim ~');
      addTearDown(s.dispose);
      s.clear();
      expect(screen(s), contains('~ vim ~'));
      expect(s.terminal.mainBuffer.height, s.terminal.viewHeight);
    });
  });

  test('the scrollback can be made shorter and longer while the session runs', () async {
    final s = session();
    addTearDown(s.dispose);
    await s.start();
    for (var i = 0; i < 500; i++) {
      s.terminal.write('line $i\r\n');
    }
    s.scrollback = 100;
    expect(s.terminal.buffer.height, 100);
    expect(screen(s), allOf(contains('line 499'), isNot(contains('line 300\n'))));
    s.scrollback = 300;
    for (var i = 500; i < 1000; i++) {
      s.terminal.write('line $i\r\n');
    }
    expect(s.terminal.buffer.height, 300);
    // Never less than the screen itself.
    s.scrollback = 1;
    expect(s.scrollback, s.terminal.viewHeight);
    s.terminal.write('still here\r\n');
    expect(screen(s), contains('still here'));
  });
}
