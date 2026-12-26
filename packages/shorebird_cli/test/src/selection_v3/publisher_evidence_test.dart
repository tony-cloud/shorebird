import 'dart:io';

import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';

import '../helpers.dart';

const _directory = '../shorebird_code_push_protocol/test/fixtures/selection-v3';

List<int> _read(String path) =>
    File(packagePath('$_directory/$path')).readAsBytesSync();

SelectionV3Json _json(String path) =>
    selectionV3Object(decodeSelectionV3Json(_read(path)));

void main() {
  useTempWorkingDirectory();
  for (final item in selectionV3Objects(_json('manifest.json')['cases'])) {
    if (item['operation'] != 'package') continue;
    test(item['id']! as String, () {
      final input = selectionV3Object(item['inputs']);
      final target = _json(input['target']! as String);
      final release = _json(input['release']! as String);
      final scope = ReleaseSelectionScope.fromJson({
        'app_id': release['app_id'],
        'release_version': release['release_version'],
        for (final key in selectionV3TargetScopeFields) key: target[key],
      }, selectionProtocol: 3);
      V3PackagedManifest verify() => verifyV3PackagedManifest(
        yamlBytes: _read(input['yaml']! as String),
        pin: _read(input['pin']! as String),
        release: release,
        scope: scope,
        minDelegations: 1,
        expectedDigest: target['manifest_sha256']! as String,
        publicationTime: input['now']! as int,
        production: input['production'] as bool? ?? false,
      );
      if (item['expected'] == 'accept') {
        expect(verify().digest, target['manifest_sha256']);
      } else {
        expect(
          verify,
          throwsA(
            isA<SelectionV3Exception>().having(
              (e) => e.code,
              'code',
              item['expected'],
            ),
          ),
        );
      }
    });
  }

  test(
    'the signed cap floors the original fractional interpreter deadline',
    () {
      expect(
        validateV3ContentExpiry('2030-01-01T00:00:00.123456789Z'),
        '1893456000',
      );
      expect(validateV3ContentExpiry(null), isNull);
      expect(
        () => validateV3ContentExpiry('2030-02-31T00:00:00Z'),
        throwsFormatException,
      );
      expect(
        () => validateV3ContentExpiry('2030-01-01T00:00:00+00:00'),
        throwsFormatException,
      );
    },
  );
}
