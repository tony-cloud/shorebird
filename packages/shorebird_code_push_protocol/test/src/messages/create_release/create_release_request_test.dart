import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';

void main() {
  group(CreateReleaseRequest, () {
    test('preserves selection fields alongside patch groups', () {
      const request = CreateReleaseRequest(
        version: '1.2.3',
        flutterRevision: 'abc123',
        selectionProtocol: 3,
        patchGroups: ['stable'],
      );
      expect(request.toJson(), {
        'version': '1.2.3',
        'flutter_revision': 'abc123',
        'selection_protocol': 3,
        'patch_groups': ['stable'],
      });
      final decoded = CreateReleaseRequest.fromJson(request.toJson());
      expect(decoded, request);
      expect(decoded.hashCode, request.hashCode);
    });

    test('can be (de)serialized', () {
      const request = CreateReleaseRequest(
        version: '1.2.3',
        flutterRevision: 'abc123',
        flutterVersion: '3.22.0',
        displayName: 'display_name',
      );
      expect(
        CreateReleaseRequest.fromJson(request.toJson()).toJson(),
        equals(request.toJson()),
      );
    });
  });
}
