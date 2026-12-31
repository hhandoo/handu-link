import '../../domain/entities/connection_settings.dart';
import '../../domain/interfaces/repositories.dart';
import 'ssh_target.dart';

/// Points a saved server at a password saved from its login prompt.
class SavedPasswordLinker {
  const SavedPasswordLinker({required this._connections, this._sftpProfiles});

  final ConnectionRepository _connections;
  final SftpProfileRepository? _sftpProfiles;

  /// Makes the record [target] came from use the credential [credentialId].
  /// False when it is gone, or goes to another server or account by now.
  ///
  /// A connection that took its login from a group gets one of its own: the
  /// password was typed for this server, not for the group.
  Future<bool> link(SshTarget target, String credentialId) async {
    final now = DateTime.now();
    if (target.profileId case final id?) {
      final saved = await _connections.getById(id);
      if (saved == null) return false;
      final inherited = saved.inheritedFields;
      final port = inherited.contains(InheritableField.port) ? target.port : saved.port;
      final username = inherited.contains(InheritableField.username) ? target.username : saved.username;
      if (!_sameAccount(target, saved.host, port, username)) return false;
      if (!inherited.contains(InheritableField.login)) {
        // Changed while the prompt was open: that choice stands.
        final taken = saved.credentialId != null && saved.credentialId != target.credentialId;
        if (taken || saved.authMethod != target.authMethod) return false;
      }
      await _connections.upsert(
        saved.copyWith(
          authMethod: target.authMethod,
          credentialId: () => credentialId,
          keyId: () => null,
          inheritedFields: {...inherited}..remove(InheritableField.login),
          updatedAt: now,
        ),
      );
      return true;
    }
    if (target.sftpProfileId case final id?) {
      final saved = await _sftpProfiles?.getById(id);
      if (saved == null || saved.authMethod != target.authMethod) return false;
      if (!_sameAccount(target, saved.host, saved.port, saved.username)) return false;
      if (saved.credentialId != null && saved.credentialId != target.credentialId) return false;
      await _sftpProfiles!.upsert(saved.copyWith(credentialId: () => credentialId, updatedAt: now));
      return true;
    }
    return false;
  }

  /// An empty [username] stands for the default one in the settings.
  static bool _sameAccount(SshTarget target, String host, int port, String username) =>
      host.toLowerCase() == target.host.toLowerCase() &&
      port == target.port &&
      (username.isEmpty || username == target.username);
}
