/// Quoting for values placed into command lines that a shell will parse.
///
/// Every module that builds a remote command from user input or from data a
/// server returned (a service name, a process id, a path, a container name)
/// quotes it with these functions after validating it with `Validators`.
/// Building commands by string interpolation without them is a bug.
library;

import 'dart:convert';

import '../utilities/format.dart';

final _plain = RegExp(r'^[A-Za-z0-9_@%+=:,./-]+$');

/// Quotes [value] for a POSIX shell (sh, bash, zsh, dash).
///
/// Values made only of safe characters are returned unchanged so commands
/// stay readable; anything else is wrapped in single quotes, inside which a
/// POSIX shell interprets nothing. A single quote is written as `'\''`.
/// NUL cannot be passed in a command line and is rejected.
String shellQuote(String value) {
  _rejectNul(value);
  if (value.isEmpty) return "''";
  if (_plain.hasMatch(value)) return value;
  return "'${value.replaceAll("'", r"'\''")}'";
}

/// A command line that runs the POSIX sh [script] whatever the login shell
/// of the account is.
///
/// sshd hands an exec request to the user's login shell, which parses it
/// before `sh` sees anything. fish reads `\'` and `\\` inside single quotes
/// as escapes, so text made with [shellQuote] does not survive it intact.
/// Here the script travels base64-encoded inside single quotes that hold no
/// backslash, no quote and no newline, which sh, bash, zsh, fish and csh all
/// read the same way. `sh` decodes it (`base64 -d`, or `-D` on older macOS)
/// and runs it; if it cannot be decoded, nothing runs and sh exits non-zero.
String loginShellCommand(String script) {
  _rejectNul(script);
  final encoded = base64.encode(utf8.encode(script));
  return "sh -c 'b=$encoded; "
      r's=$(echo "$b" | base64 -d 2>/dev/null || echo "$b" | base64 -D) && eval "$s"'
      "'";
}

/// The line that takes an interactive shell to [folder], for typing into a
/// terminal, or an [ArgumentError] when no line is safe for every shell.
/// Check [canTypeFolder] first.
String changeFolderCommand(String folder) {
  if (!canTypeFolder(folder)) throw ArgumentError.value(printable(folder), 'folder', 'cannot be typed safely');
  return 'cd -- ${shellQuote(folder)}';
}

/// Whether [folder] can be typed into whatever shell the account has.
///
/// Folder names come from the server. A control character is a key press to
/// a terminal (Ctrl+C, Enter) whatever quotes are around it; fish reads a
/// backslash inside single quotes as an escape, and csh expands "!" there.
bool canTypeFolder(String folder) => folder.startsWith('/') && !_untypeable.hasMatch(folder);

final _untypeable = RegExp(r'[\x00-\x1f\x7f-\x9f\\!]');

void _rejectNul(String value) {
  if (value.contains('\u0000')) {
    throw ArgumentError.value(value.replaceAll('\u0000', r'\0'), 'value', 'contains a NUL character');
  }
}
