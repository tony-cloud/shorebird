import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

void main() {
  const requestId = '22222222-2222-4222-8222-222222222222';
  const digest =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  SelectionV3Json body(String action) => {
    'version': 3,
    'expected_generation': '12',
    'expected_delegation_sha256': digest,
    'request_id': requestId,
    'action': action,
  };

  group('release activation', () {
    const common = {
      'version': 3,
      'request_id': requestId,
      'platform': 'android',
      'arches': ['aarch64'],
      'status': 'active',
    };
    const groups = ['stable', 'beta'];
    Future<SelectionV3Json> activate({
      List<String>? requested,
      List<String>? echoed,
    }) async {
      final input = {
        ...common,
        'expected_generation': '12',
        'expected_delegation_sha256': digest,
        'patch_groups': ?requested,
      };
      final client = CodePushClient(
        hostedUri: Uri.parse('https://patches.example.test/team'),
        httpClient: MockClient((request) async {
          expect(request.method, 'PATCH');
          expect(request.url.path, '/team/api/v1/apps/app-id/releases/7');
          expect(request.body, encodeSelectionV3Json(input));
          return http.Response(
            jsonEncode({
              ...common,
              'generation': '12',
              'delegation_sha256': digest,
              'patch_groups': ?echoed,
            }),
            200,
          );
        }),
      );
      addTearDown(client.close);
      return client.activateV3Release(
        appId: 'app-id',
        releaseId: 7,
        body: input,
      );
    }

    test('omits patch groups for existing publishers', () async {
      expect(await activate(), isNot(contains('patch_groups')));
    });

    test('attaches groups with the authority and architecture set', () async {
      final result = await activate(requested: groups, echoed: groups);
      expect(result['patch_groups'], groups);
    });

    test('refuses missing, reordered and unsolicited memberships', () async {
      for (final result in [
        () => activate(requested: groups),
        () => activate(requested: groups, echoed: ['beta', 'stable']),
        () => activate(echoed: groups),
      ]) {
        await expectLater(
          result(),
          throwsA(
            isA<SelectionV3Exception>().having(
              (error) => error.code,
              'code',
              'scope_mismatch',
            ),
          ),
        );
      }
    });
  });

  for (final action in SelectionV3PatchAction.values) {
    test('posts the authority-qualified ${action.name} request', () async {
      final input = body(action.name);
      final receipt = {
        'version': 3,
        'generation': '12',
        'delegation_sha256': digest,
        'request_id': requestId,
        'patch_id': '42',
        'action': action.name,
      };
      final client = CodePushClient(
        hostedUri: Uri.parse('https://patches.example.test/team'),
        httpClient: MockClient((request) async {
          expect(request.method, 'POST');
          expect(
            request.url.path,
            '/team/api/v1/apps/app-id/releases/7/patches/42/${action.name}',
          );
          expect(request.headers['content-type'], 'application/json');
          expect(request.body, encodeSelectionV3Json(input));
          return http.Response(jsonEncode(receipt), 200);
        }),
      );
      expect(
        await client.changeV3PatchEligibility(
          appId: 'app-id',
          releaseId: 7,
          patchId: '42',
          action: action,
          body: input,
        ),
        receipt,
      );
    });
  }

  test('does not send a request with a different action than its route', () {
    final client = CodePushClient(
      hostedUri: Uri.parse('https://patches.example.test'),
      httpClient: MockClient((_) async => fail('Unmatched mutation sent')),
    );
    return expectLater(
      client.changeV3PatchEligibility(
        appId: 'app-id',
        releaseId: 7,
        patchId: '42',
        action: SelectionV3PatchAction.rollback,
        body: body('rollforward'),
      ),
      throwsA(
        isA<SelectionV3Exception>().having(
          (error) => error.code,
          'code',
          'scope_mismatch',
        ),
      ),
    );
  });
}
