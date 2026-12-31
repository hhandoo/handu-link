import '../../domain/entities/connection_settings.dart';
import '../../domain/interfaces/repositories.dart';
import 'ssh_target.dart';

/// Points a saved server at a password saved from its login prompt.
class SavedPasswordLinker {
  const SavedPasswordLinker({required this._connections, this._sftpProfiles});

  final ConnectionRepository _connections;
  final SftpProfileRepository? _sftpProfiles;

  /// Makes the record [target] came from use the credential [credentialId].
  /// False when it is gone, or goes to another server by now.
  ///
  /// A connection that took its login from a group gets one of its own: the
  /// password was typed for this server, not for the group.
  Future<bool> link(SshTarget target, String credentialId) async {
    final now = DateTime.now();
    if (target.profileId case final id?) {
      final saved = await _connections.getById(id);
      if (saved == null || !_sameHost(saved.host, target)) return false;
      if (!saved.inheritedFields.contains(InheritableField.login)) {
        // Changed while the prompt was open: that choice stands.
        final taken = saved.credentialId != null && saved.credentialId != target.credentialId;
        if (taken || saved.authMethod != target.authMethod) return false;
      }
      await _connections.upsert(
        saved.copyWith(
          authMethod: target.authMethod,
          credentialId: () => credentialId,
          keyId: () => null,
          inheritedFields: {...saved.inheritedFields}..remove(InheritableField.login),
          updatedAt: now,
        ),
      );
      return true;
    }
    if (target.sftpProfileId case final id?) {
      final saved = await _sftpProfiles?.getById(id);
      if (saved == null || saved.authMethod != target.authMethod || !_sameHost(saved.host, target)) return false;
      if (saved.credentialId != null && saved.credentialId != target.credentialId) return false;
      await _sftpProfiles!.upsert(saved.copyWith(credentialId: () => credentialId, updatedAt: now));
      return true;
    }
    return false;
  }

  static bool _sameHost(String host, SshTarget target) => host.toLowerCase() == target.host.toLowerCase();
}
