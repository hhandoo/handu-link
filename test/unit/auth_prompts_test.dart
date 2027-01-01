import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/features/ssh/auth_prompts.dart';

void main() {
  bool password(String prompt, {bool echo = false, String name = '', String instruction = '', int prompts = 1}) =>
      isAccountPasswordPrompt(
        SSHUserInfoRequest(name, instruction, [for (var i = 0; i < prompts; i++) SSHUserInfoPrompt(prompt, echo)]),
        username: 'token',
        host: 'new-code.example.com',
      );

  test('the account password, as servers ask for it', () {
    for (final p in ['Password: ', 'Password:', 'password for token:', "token@new-code.example.com's password: "]) {
      expect(password(p), isTrue, reason: p);
    }
    expect(password('Password for token@new-code.example.com:'), isTrue);
  });

  test('anything else is for the user', () {
    for (final p in [
      'One-time password (OATH) for `ann\': ',
      'One time password: ',
      'OTP password: ',
      'Password + token: ',
      'Password or passcode: ',
      'PIN password: ',
      'New password: ',
      'Retype new password: ',
      'Second factor password: ',
      'Verification code: ',
      'Passcode: ',
      'S/Key Password: ',
      'SecurID password: ',
      'Dynamic password: ',
      'Second password: ',
      '',
    ]) {
      expect(password(p), isFalse, reason: p);
    }
    expect(password('Password: ', echo: true), isFalse);
    expect(password('Password: ', prompts: 2), isFalse);
    expect(password('Password: ', instruction: 'Enter your one-time password'), isFalse);
    expect(password('Password: ', name: 'Your password has expired'), isFalse);
  });
}
