import 'package:uuid/uuid.dart';

import '../../core/errors/app_exception.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import '../../domain/interfaces/repositories.dart';
import '../../domain/services/connection_settings_resolver.dart';
import '../activity/activity_recorder.dart';
import '../credentials/credential_vault.dart';

/// One way a change to a group's settings widens what its connections do.
class GroupImpact {
  const GroupImpact(this.field, this.message, this.connections);
  final InheritableField field;
  final String message;

  /// Names of the connections that take the field from the group.
  final List<String> connections;
}

/// Group settings: saving them with an impact check, applying them to
/// existing connections, and deleting a group without silently changing
/// how its connections behave.
class GroupService {
  GroupService({
    required this.groups,
    required this.settings,
    required this.connections,
    required this.vault,
    this.activity,
  });

  final GroupRepository groups;
  final GroupSettingsRepository settings;
  final ConnectionRepository connections;
  final CredentialVault vault;
  final ActivityRecorder? activity;

  /// The connections in [groupId] and its subgroups.
  Future<List<ConnectionProfile>> members(String groupId) async {
    final tree = GroupTree(await groups.getAll());
    final ids = {groupId, ...tree.descendants(groupId)};
    return [
      for (final c in await connections.getAll())
        if (c.groupId != null && ids.contains(c.groupId)) c,
    ];
  }

  /// The risky changes [after] makes against [before] for the connections
  /// that take each field from this group now: a password or key newly
  /// offered, a looser command policy, agent forwarding turned on, a
  /// changed startup command, a changed jump.
  Future<List<GroupImpact>> previewImpact(GroupDefaults? before, GroupDefaults after, AppSettings app) async {
    final byId = {for (final g in await groups.getAll()) g.id: g};
    final current = {for (final d in await settings.getAll()) d.groupId: d};
    return _impact(app, before: (byId, current), after: (byId, {...current, after.groupId: after}));
  }

  /// [previewImpact] for moving the group [groupId] under [parentId] (null
  /// for the top level).
  Future<List<GroupImpact>> previewMove(String groupId, String? parentId, AppSettings app) async {
    final byId = {for (final g in await groups.getAll()) g.id: g};
    final current = {for (final d in await settings.getAll()) d.groupId: d};
    return _impact(app, before: (byId, current), after: (_moved(byId, groupId, parentId), current));
  }

  static Map<String, ConnectionGroup> _moved(Map<String, ConnectionGroup> byId, String groupId, String? parentId) => {
    ...byId,
    groupId: ?byId[groupId]?.copyWith(parentId: () => parentId),
  };

  Future<List<GroupImpact>> _impact(AppSettings app, {required _Tree before, required _Tree after}) async {
    const resolver = ConnectionSettingsResolver();
    final changed = <InheritableField, List<String>>{};
    for (final c in await connections.getAll()) {
      if (c.inheritedFields.isEmpty || c.groupId == null) continue;
      final was = resolver.resolve(c, groups: before.$1, defaults: before.$2, appDefaults: app);
      final now = resolver.resolve(c, groups: after.$1, defaults: after.$2, appDefaults: app);
      void note(InheritableField f, bool risky) {
        if (risky && c.inheritedFields.contains(f)) changed.putIfAbsent(f, () => []).add(c.name);
      }

      note(
        InheritableField.login,
        now.authMethod != was.authMethod || now.keyId != was.keyId || now.credentialId != was.credentialId,
      );
      note(InheritableField.executionPolicy, _looser(now.executionPolicy, was.executionPolicy));
      note(InheritableField.agentForwarding, now.agentForwarding.allowsMoreThan(was.agentForwarding));
      note(InheritableField.startupCommand, now.startupCommand != was.startupCommand);
      note(InheritableField.jump, now.jumpHostId != was.jumpHostId || now.proxyJump != was.proxyJump);
      note(InheritableField.proxy, now.proxyId != was.proxyId);
    }
    return [
      for (final MapEntry(key: f, value: names) in changed.entries)
        GroupImpact(f, switch (f) {
          InheritableField.login => 'A different password or key is offered to their servers.',
          InheritableField.executionPolicy => 'Commands from the app are allowed more freely.',
          InheritableField.agentForwarding => 'Their servers may use the keys in your SSH agent.',
          InheritableField.startupCommand => 'A different command runs when a terminal opens.',
          InheritableField.jump => 'They are reached through a different jump host.',
          InheritableField.proxy => 'They are reached through a different proxy, or without one.',
          _ => f.label,
        }, names),
    ];
  }

  static bool _looser(ExecutionPolicy now, ExecutionPolicy was) {
    int rank(ExecutionPolicy p) => switch (p) {
      ExecutionPolicy.off => 0,
      ExecutionPolicy.readOnly => 1,
      ExecutionPolicy.approval => 2,
    };
    return rank(now) > rank(was);
  }

  /// Why [after] cannot be saved, or null: a jump host chain that loops once
  /// the group's jump applies.
  Future<String?> jumpLoop(GroupDefaults after, AppSettings app) async => _loop(await connections.getAll(), (
    {for (final g in await groups.getAll()) g.id: g},
    {for (final d in await settings.getAll()) d.groupId: d, after.groupId: after},
  ), app);

  /// Whether [profile], saved as it is, would reach its server through a
  /// chain of saved jump hosts that loops, group settings applied.
  Future<bool> connectionJumpLoop(ConnectionProfile profile, AppSettings app) async {
    final all = {for (final c in await connections.getAll()) c.id: c, profile.id: profile};
    final tree = (
      {for (final g in await groups.getAll()) g.id: g},
      {for (final d in await settings.getAll()) d.groupId: d},
    );
    return _loop(all.values, tree, app, from: profile.id) != null;
  }

  static String? _loop(Iterable<ConnectionProfile> all, _Tree tree, AppSettings app, {String? from}) {
    const resolver = ConnectionSettingsResolver();
    final jumps = {
      for (final c in all) c.id: resolver.resolve(c, groups: tree.$1, defaults: tree.$2, appDefaults: app).jumpHostId,
    };
    final names = {for (final c in all) c.id: c.name};
    for (final start in from == null ? jumps.keys : [from]) {
      final seen = <String>{start};
      var cur = jumps[start];
      while (cur != null) {
        if (!seen.add(cur)) {
          return 'With this jump host, "${names[start]}" would reach its server through a loop '
              '(${seen.map((id) => names[id] ?? id).join(' → ')}).';
        }
        cur = jumps[cur];
      }
    }
    return null;
  }

  /// The connections that can be the jump host in place of [id]: all but
  /// those reached through it themselves, group settings applied, which
  /// would make a loop.
  Future<List<ConnectionProfile>> jumpHostReplacements(String id, AppSettings app) async {
    const resolver = ConnectionSettingsResolver();
    final all = await connections.getAll();
    final byId = {for (final g in await groups.getAll()) g.id: g};
    final defaults = {for (final d in await settings.getAll()) d.groupId: d};
    final jumps = {
      for (final c in all) c.id: resolver.resolve(c, groups: byId, defaults: defaults, appDefaults: app).jumpHostId,
    };
    bool usesIt(ConnectionProfile c) {
      if (c.id == id || c.jumpHostId == id) return true;
      final seen = <String>{};
      for (String? cur = c.id; cur != null && seen.add(cur); cur = jumps[cur]) {
        if (jumps[cur] == id) return true;
      }
      return false;
    }

    return all.where((c) => !usesIt(c)).toList();
  }

  /// Moves the group [groupId] under [parentId], or to the top level.
  /// Refuses a move into itself, or one that makes a jump loop.
  Future<void> moveGroup(String groupId, String? parentId, AppSettings app) async {
    final all = await groups.getAll();
    final group = all.where((g) => g.id == groupId).firstOrNull;
    if (group == null) throw AppException(FailureKind.notFound, 'The group no longer exists.');
    if (parentId != null && (parentId == groupId || GroupTree(all).wouldCycle(groupId, parentId))) {
      throw AppException(FailureKind.validation, 'A group cannot be moved into itself.');
    }
    final byId = {for (final g in all) g.id: g};
    final defaults = {for (final d in await settings.getAll()) d.groupId: d};
    final saved = await connections.getAll();
    if (_loop(saved, (_moved(byId, groupId, parentId), defaults), app) case final loop?
        when _loop(saved, (byId, defaults), app) == null) {
      throw AppException(FailureKind.validation, loop);
    }
    await groups.upsert(group.copyWith(parentId: () => parentId));
  }

  /// Saves [defaults] for its group, with secret variable values in the
  /// credential store under the group. Refuses a jump loop.
  Future<GroupDefaults> save(GroupDefaults defaults, AppSettings app, {GroupDefaults? previous}) async {
    if (await jumpLoop(defaults, app) case final loop?) throw AppException(FailureKind.validation, loop);
    final d = await vault.withEnvVars(
      SecretScope.group(defaults.groupId),
      defaults.envVars ?? const [],
      previous: previous?.envVars ?? const [],
      save: (stored) async {
        final d = defaults.envVars == null ? defaults : defaults.copyWith(envVars: () => stored);
        await settings.save(d);
        return d;
      },
    );
    final group = (await groups.getAll()).where((g) => g.id == d.groupId).firstOrNull;
    await activity?.record(
      ActivityCategory.configuration,
      'group_settings_updated',
      outcome: ActivityOutcome.success,
      summary: 'Changed the settings of the group "${group?.name ?? d.groupId}"',
      details: {
        'fields': [
          for (final f in InheritableField.values)
            if (d.sets(f)) f.name,
        ].join(','),
      },
    );
    return d;
  }

  /// Makes [connectionIds] take [fields] from their groups. Their own values
  /// stay stored, for when they stop.
  Future<int> applyToExisting(Iterable<String> connectionIds, Set<InheritableField> fields) async {
    var n = 0;
    for (final id in connectionIds) {
      final c = await connections.getById(id);
      if (c == null) continue;
      final next = {...c.inheritedFields, ...fields};
      if (next.length == c.inheritedFields.length) continue;
      await connections.upsert(c.copyWith(inheritedFields: next, updatedAt: DateTime.now()));
      n++;
    }
    await activity?.record(
      ActivityCategory.configuration,
      'group_settings_applied',
      outcome: ActivityOutcome.success,
      summary: 'Made ${plural(n, 'connection')} use their group\'s settings',
      details: {'fields': fields.map((f) => f.name).join(',')},
    );
    return n;
  }

  /// Deletes the group [groupId]: its subgroups and connections move to its
  /// parent. With [keepValues] (the default choice) each connection keeps
  /// the values it got from this group: they are copied into the
  /// connection, secret variables too, and it stops inheriting those
  /// fields (variables that other groups above it set still come from
  /// them). Without it, connections take their new parent's settings.
  Future<void> deleteGroup(String groupId, {required bool keepValues, required AppSettings app}) async {
    if (keepValues) {
      final mine = await settings.get(groupId);
      if (mine != null && !mine.isEmpty) {
        final byId = {for (final g in await groups.getAll()) g.id: g};
        final all = {for (final d in await settings.getAll()) d.groupId: d};
        for (final c in await members(groupId)) {
          if (c.inheritedFields.isEmpty) continue;
          // Fields whose value comes from this group now. Variables merge
          // from every group above, so they are looked at one by one.
          final from = <InheritableField>{
            for (final f in c.inheritedFields)
              if (f != InheritableField.envVars && _nearest(f, c.groupId!, byId, all)?.groupId == groupId) f,
          };
          final takesVars = c.inheritedFields.contains(InheritableField.envVars) && mine.sets(InheritableField.envVars);
          if (from.isEmpty && !takesVars) continue;
          await _keep(c, from, takesVars ? mine : null, byId, all, app);
        }
      }
    }
    await vault.deleteGroup(groupId);
  }

  static GroupDefaults? _nearest(
    InheritableField f,
    String groupId,
    Map<String, ConnectionGroup> byId,
    Map<String, GroupDefaults> all,
  ) {
    for (final id in ConnectionSettingsResolver.ancestry(groupId, byId)) {
      final d = all[id];
      if (d != null && d.sets(f)) return d;
    }
    return null;
  }

  /// Copies the values [c] gets from the group being deleted: [fields], and
  /// the variables of [variables] when that is not null.
  Future<void> _keep(
    ConnectionProfile c,
    Set<InheritableField> fields,
    GroupDefaults? variables,
    Map<String, ConnectionGroup> byId,
    Map<String, GroupDefaults> all,
    AppSettings app,
  ) async {
    const resolver = ConnectionSettingsResolver();
    // The values as used now, for the fields this group gives; everything
    // else as the connection stores it.
    final now = resolver.resolve(
      c.copyWith(inheritedFields: fields),
      groups: byId,
      defaults: all,
      appDefaults: app,
    );
    final kept = now.copyWith(
      inheritedFields: c.inheritedFields.difference(fields),
      envVars: c.envVars,
      updatedAt: DateTime.now(),
    );
    if (variables == null) {
      await connections.upsert(kept);
      return;
    }
    // The variables in use that come from this group become the
    // connection's own, secret values copied into its scope. One that a
    // nearer group or the connection sets itself is not in use.
    final used = resolver.resolveDetailed(c, groups: byId, defaults: all, appDefaults: app).envVarGroups;
    final added = <ConnectionEnvVar>[];
    for (final v in variables.envVars ?? const <ConnectionEnvVar>[]) {
      if (used[v.id] != variables.groupId) continue;
      if (!v.secret) {
        added.add(ConnectionEnvVar(id: const Uuid().v4(), name: v.name, value: v.value));
        continue;
      }
      final value = await vault.readEnvSecret(SecretScope.group(variables.groupId), v.id);
      if (value == null || !SecretScope.isUsableId(c.id)) continue;
      added.add(ConnectionEnvVar(id: const Uuid().v4(), name: v.name, value: value, secret: true));
    }
    final others = ConnectionSettingsResolver.ancestry(
      c.groupId!,
      byId,
    ).any((id) => id != variables.groupId && (all[id]?.sets(InheritableField.envVars) ?? false));
    final next = kept.copyWith(
      inheritedFields: others ? null : kept.inheritedFields.difference({InheritableField.envVars}),
    );
    final merged = [...c.envVars, ...added].take(ConnectionEnvVar.maxCount).toList();
    if (!SecretScope.isUsableId(c.id)) {
      await connections.upsert(next.copyWith(envVars: merged));
      return;
    }
    await vault.withEnvVars(
      SecretScope.connection(c.id),
      merged,
      previous: c.envVars,
      save: (stored) => connections.upsert(next.copyWith(envVars: stored)),
    );
  }
}

/// The groups by id, and their settings by group id.
typedef _Tree = (Map<String, ConnectionGroup>, Map<String, GroupDefaults>);
