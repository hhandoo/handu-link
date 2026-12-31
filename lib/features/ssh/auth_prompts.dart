import 'package:dartssh2/dartssh2.dart';

/// Whether [request] asks for the account's password, so that a saved one
/// may answer it: one hidden prompt that says "password" and nothing that
/// makes it another secret (a one-time password, a token or PIN code, a new
/// password to choose).
///
/// Errs towards false: the user then sees the prompt and answers it.
bool isAccountPasswordPrompt(SSHUserInfoRequest request, {String username = '', String host = ''}) {
  if (request.prompts.length != 1 || request.prompts.single.echo) return false;
  // The account's or the server's name may hold any of the words below. Only
  // where a prompt names them: "token" on its own is no user name.
  final names = [
    if (username.isNotEmpty) ...['${RegExp.escape(username)}@\\S*', 'for [`"\']?${RegExp.escape(username)}(?!\\w)'],
    if (host.isNotEmpty) '@${RegExp.escape(host)}',
  ];
  final named = names.isEmpty ? null : RegExp(names.join('|'), caseSensitive: false);
  String bare(String text) => (named == null ? text : text.replaceAll(named, ' ')).toLowerCase();

  final prompt = bare(request.prompts.single.promptText);
  if (!prompt.contains('password')) return false;
  return !_otherSecret.hasMatch('$prompt\n${bare(request.name)}\n${bare(request.instruction)}');
}

final _otherSecret = RegExp(
  r'one[- ]?time|two[- ]?factor|\b(?:otp|totp|hotp|oath|2fa|mfa|duo|yubikey|token|tokencode|passcode|code|pin|'
  r'factor|second|securid|s/key|challenge|dynamic|temporary|verification|authenticator|new|retype|re-?enter|'
  r'repeat|again|confirm|expired|change)\b',
);
