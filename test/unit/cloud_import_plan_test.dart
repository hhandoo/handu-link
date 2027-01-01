import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/cloud/cloud_import_plan.dart';
import 'package:handu_link/features/cloud/cloud_models.dart';
import 'package:handu_link/features/connections/ui/connection_actions.dart';

void main() {
  ConnectionProfile saved(String id, String host, {String cloudId = 'i-1'}) => ConnectionProfile(
    id: id,
    name: id,
    host: host,
    username: 'u',
    metadata: {CloudMetadata.provider: 'aws', CloudMetadata.id: cloudId, CloudMetadata.source: '@'},
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  );
  List<CloudPlanRow> plan(List<CloudServer> servers, List<ConnectionProfile> connections) => CloudImportPlanner.plan(
    CloudProvider.aws,
    servers,
    connections,
    addressChoice: AddressChoice.publicIp,
    source: '@',
  );

  test('every connection for the same server gets its own row', () {
    const server = CloudServer(provider: CloudProvider.aws, id: 'i-1', name: 'web', publicIp: '203.0.113.9');
    final rows = plan([server], [saved('a', '203.0.113.1'), saved('b', '203.0.113.9'), saved('c', '203.0.113.2')]);
    expect(rows.map((r) => (r.id, r.status)), [
      ('a', CloudRowStatus.addressChanged),
      ('b', CloudRowStatus.alreadyImported),
      ('c', CloudRowStatus.addressChanged),
    ]);
  });

  test('and is reported when the server is gone', () {
    final rows = plan([], [saved('a', '203.0.113.1'), saved('b', '203.0.113.1')]);
    expect(rows.map((r) => (r.id, r.status)), [('a', CloudRowStatus.notInCloud), ('b', CloudRowStatus.notInCloud)]);
  });

  test('a duplicate is not taken for the server the cloud lists', () {
    final original = saved('a', '203.0.113.1');
    final copy = duplicateOf(original.copyWith(metadata: {...original.metadata, 'rack': '7'}), DateTime(2027));
    expect(copy.metadata, {'rack': '7'});
    expect(copy.id, isNot('a'));
    expect(plan([], [original, copy]).map((r) => r.id), ['a']);
  });
}
