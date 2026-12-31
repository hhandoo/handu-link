import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/features/terminal/terminal_links.dart';
import 'package:xterm2/xterm.dart' hide TerminalThemes;

void main() {
  Terminal screen(String text, {int columns = 80}) => Terminal()
    ..resize(columns, 10)
    ..write(text);

  test('an address is found at any of its cells and nowhere else', () {
    final t = screen('go to (https://example.com/a_(b)), now');
    String? at(int x) => TerminalLinks.at(t, CellOffset(x, 0));
    const url = 'https://example.com/a_(b)';
    expect(at(6), isNull);
    expect(at(7), url);
    expect(at(7 + url.length - 1), url);
    expect(at(7 + url.length), isNull);
    expect(at(79), isNull);
    expect(TerminalLinks.at(t, const CellOffset(0, 500)), isNull);
  });

  test('a wrapped address is put back together, after wide characters too', () {
    final t = screen('漢字 https://example.com/a/long/path?x=1#y end', columns: 20);
    for (final cell in [const CellOffset(6, 0), const CellOffset(3, 1), const CellOffset(0, 2)]) {
      expect(TerminalLinks.at(t, cell), 'https://example.com/a/long/path?x=1#y', reason: '$cell');
    }
    expect(TerminalLinks.at(t, const CellOffset(1, 0)), isNull);
  });

  test('punctuation around an address is not part of it', () {
    for (final (text, url) in [
      ('https://a.example/x.', 'https://a.example/x'),
      ('https://a.example/x?!', 'https://a.example/x'),
      ('"https://a.example/x"', 'https://a.example/x'),
      ('<https://a.example/>', 'https://a.example/'),
      ('[https://a.example/x]', 'https://a.example/x'),
    ]) {
      expect(TerminalLinks.at(screen(text), const CellOffset(3, 0)), url, reason: text);
    }
  });

  test('only web pages without hidden characters open', () {
    expect(TerminalLinks.openable('https://a.example/x')?.host, 'a.example');
    expect(TerminalLinks.openable('HTTP://a.example'), isNotNull);
    for (final bad in [
      'file:///etc/passwd',
      'ssh://a.example',
      'javascript:alert(1)',
      'https:///x',
      'https://a.example/\u202egnp.exe',
      'https://a.example/a b',
      'not a link',
      '',
    ]) {
      expect(TerminalLinks.openable(bad), isNull, reason: bad);
    }
  });
}
