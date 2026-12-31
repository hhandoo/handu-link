import '../../core/errors/app_exception.dart';
import '../../core/security/shell.dart';
import '../../core/security/validators.dart';
import '../../domain/entities/entities.dart';
import '../ssh/ssh_target.dart';

/// The `ssh` command that reaches [target] as the app does: port, user and
/// every jump host, each quoted for a POSIX shell. Options the command line
/// cannot carry (a saved proxy, environment variables) are left out.
///
/// The command is made to be pasted into a shell, so a connection from a
/// crafted file must not get an option or a second command into it: a host
/// or user that starts with `-` or holds control characters is refused.
String sshCommandFor(SshTarget target) {
  String userAt(SshTarget t) {
    if (t.username.trim().isEmpty) return '';
    if (Validators.sshUsername(t.username) case final problem?) throw _refused(t, problem);
    return '${t.username.trim()}@';
  }

  String host(SshTarget t) {
    if (Validators.sshHost(t.host) case final problem?) throw _refused(t, problem);
    return t.host.trim();
  }

  String hop(SshTarget t) {
    final h = host(t);
    final user = userAt(t);
    if (user.isNotEmpty && !Validators.isOpenSshJumpUser(t.username.trim())) {
      throw _refused(t, 'ssh cannot safely take this user name for a jump host.');
    }
    return '$user${h.contains(':') ? '[$h]' : h}${t.port == 22 ? '' : ':${t.port}'}';
  }

  return [
    'ssh',
    if (target.port != 22) '-p ${target.port}',
    if (target.jumpChain.isNotEmpty) '-J ${shellQuote(target.jumpChain.map(hop).join(','))}',
    if (target.agentForwarding == AgentForwarding.on) '-A',
    shellQuote('${userAt(target)}${host(target)}'),
  ].join(' ');
}

AppException _refused(SshTarget t, String problem) => AppException(
  FailureKind.validation,
  'No command was made for "${t.label}". $problem',
  hint: 'Edit the connection first.',
);
