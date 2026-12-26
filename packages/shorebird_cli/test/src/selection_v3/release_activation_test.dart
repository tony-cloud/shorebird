import 'package:mocktail/mocktail.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';

void main() {
  useTempWorkingDirectory();
  const platform = ReleasePlatform.linux;
  const fields = {
    'platform': 'linux',
    'arches': ['aarch64'],
    'request_id': '22222222-2222-4222-8222-222222222222',
    'status': 'active',
    'patch_groups': ['stable'],
  };
  const body = {
    ...fields,
    'expected_generation': '1',
    'expected_delegation_sha256': 'original',
  };
  const receipt = {
    ...fields,
    'generation': '1',
    'delegation_sha256': 'original',
  };

  Release current(ReleaseStatus status, List<String> groups) => Release(
    appId: 'app',
    id: 7,
    version: '1.2.3+4',
    flutterRevision: 'revision',
    selectionProtocol: 3,
    platforms: {platform: ReleasePlatformDetails(status: status)},
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    patchGroups: groups,
  );

  final publication = V3ReleasePublication(
    appId: 'app',
    release: current(ReleaseStatus.draft, []),
    platform: platform,
    arches: const ['aarch64'],
    hosts: const {},
    nativeLimit: null,
    patchGroups: const ['stable'],
  );

  Future<void> recover(Release latest) async {
    final client = MockCodePushClientWrapper();
    when(
      () => client.getRelease(appId: 'app', releaseVersion: '1.2.3+4'),
    ).thenAnswer((_) async => latest);
    await runScoped(
      () => publication.confirmActivation(body, receipt, replayed: true),
      values: {codePushClientWrapperRef.overrideWith(() => client)},
    );
  }

  test('accepts a replay if the platform and requested groups remain', () {
    return recover(current(ReleaseStatus.active, ['beta', 'stable']));
  });

  test('refuses a historical receipt after deactivation', () async {
    final deactivated = Release.fromJson({
      ...current(ReleaseStatus.inactive, ['stable']).toJson(),
      'platform_statuses': const {'linux': 'inactive'},
    });
    await expectLater(
      recover(deactivated),
      throwsA(
        isA<SelectionV3Exception>().having(
          (e) => e.message,
          'message',
          contains('new --authority-work-dir'),
        ),
      ),
    );
  });

  test('refuses a historical receipt after membership removal', () async {
    await expectLater(
      recover(current(ReleaseStatus.active, ['beta'])),
      throwsA(
        isA<SelectionV3Exception>().having(
          (e) => e.message,
          'message',
          contains('shorebird patch-groups add'),
        ),
      ),
    );
  });
}
