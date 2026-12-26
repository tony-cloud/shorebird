import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/selection_v3/update_service_trust.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../helpers.dart';

const _fixture = 'test/src/selection_v3/fixtures/first-party-tls';
const _digest =
    '2ba26538b3675cca7fa83b71b8cd0b482e96732b94b3865119f894d5648c89d0';

String read(String path) =>
    File(packagePath('$_fixture/$path')).readAsStringSync();

void main() {
  useTempWorkingDirectory();
  test('refuses an ambiguous host with an empty hexadecimal suffix', () {
    expect(
      () => validateShorebirdPrivateUpdateBase('https://updates.0x'),
      throwsFormatException,
    );
  });

  final manifest = jsonDecode(read('manifest.json')) as Map<String, Object?>;
  final files = manifest['files_sha256']! as Map<String, Object?>;
  final cases = (manifest['cases']! as List<Object?>)
      .cast<Map<String, Object?>>();
  test('CA and YAML inputs match the frozen first-party TLS vectors', () {
    expect(
      sha256.convert(utf8.encode(read('manifest.json'))).toString(),
      _digest,
    );
    for (final MapEntry(:key, :value) in files.entries) {
      if (key.startsWith('ca-values/') || key.startsWith('yaml/')) {
        expect(
          sha256.convert(utf8.encode(read(key))).toString(),
          value,
          reason: key,
        );
      }
    }
  });

  for (final item in cases) {
    final operation = item['operation']! as String;
    if (!const {'ca', 'yaml', 'origin'}.contains(operation)) {
      continue;
    }
    final inputs = item['inputs']! as Map<String, Object?>;
    final time = DateTime.parse(
      (inputs['now'] ?? manifest['validation_time'])! as String,
    );
    final accepted = item['expected'] == 'accept';
    test(item['id']! as String, () {
      switch (operation) {
        case 'ca':
          expect(
            () => verifyShorebirdUpdateServiceCertificate(
              read(inputs['value_file']! as String),
              time,
            ),
            accepted ? returnsNormally : throwsFormatException,
          );
        case 'yaml':
          final yaml = read(inputs['yaml_file']! as String);
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(yaml) as YamlMap,
              yaml,
              time,
            ),
            accepted
                ? returnsNormally
                : throwsA(anyOf(isA<FormatException>(), isA<YamlException>())),
          );
        case 'origin':
          Uri validate() =>
              validateShorebirdPrivateUpdateBase(inputs['base_url']);
          if (!accepted) {
            expect(validate, throwsFormatException);
            return;
          }
          final uri = validate();
          expect(uri.origin, inputs['origin']);
          expect(uri.path.replaceFirst(RegExp(r'/$'), ''), inputs['prefix']);
      }
    });
  }

  group('update_service_spki_pins', () {
    const pinA = 'sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
    const pinB = 'sha256/AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=';
    final time = DateTime.utc(2030);

    test('accepts 2..8 unique canonical pins on hardened protocol 3 YAML', () {
      for (final profile in <String>['hardened', 'hardened-diversified']) {
        final yaml =
            'app_id: app\n'
            'base_url: https://updates.example.com\n'
            'security_profile: $profile\n'
            'selection_protocol: 3\n'
            'security_development_exceptions: false\n'
            'update_service_spki_pins: $pinA,$pinB\n';
        expect(
          () => verifyShorebirdSignedUpdateServiceTrust(
            loadYaml(yaml) as YamlMap,
            yaml,
            time,
          ),
          returnsNormally,
        );
      }
    });

    test('rejects invalid, single, duplicate, nested, dev, or non-v3 pins', () {
      const base =
          'app_id: app\n'
          'base_url: https://updates.example.com\n'
          'security_profile: hardened\n'
          'selection_protocol: 3\n'
          'security_development_exceptions: false\n';
      final cases = <String>[
        '${base}update_service_spki_pins: $pinA\n',
        '${base}update_service_spki_pins: $pinA,$pinA\n',
        '${base}update_service_spki_pins: $pinA,sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\n',
        '${base}update_service_spki_pins: "$pinA,$pinB"\n',
        '${base}nested:\n  update_service_spki_pins: $pinA,$pinB\n',
        'app_id: app\nbase_url: https://updates.example.com\nsecurity_profile: hardened\nselection_protocol: 3\nsecurity_development_exceptions: true\nupdate_service_spki_pins: $pinA,$pinB\n',
        'app_id: app\nbase_url: https://updates.example.com\nsecurity_profile: hardened\nselection_protocol: 2\nsecurity_development_exceptions: false\nupdate_service_spki_pins: $pinA,$pinB\n',
        'app_id: app\nbase_url: http://updates.example.com\nsecurity_profile: hardened\nselection_protocol: 3\nsecurity_development_exceptions: false\nupdate_service_spki_pins: $pinA,$pinB\n',
      ];
      for (final yaml in cases) {
        expect(
          () => verifyShorebirdSignedUpdateServiceTrust(
            loadYaml(yaml) as YamlMap,
            yaml,
            time,
          ),
          throwsFormatException,
          reason: yaml,
        );
      }
    });

    test(
      'assertV3SourceUpdateServiceTrust admits production toolchains and '
      'refuses development, legacy, or malformed source SPKI pins',
      () {
        final tempDir = Directory.systemTemp.createTempSync('spki_trust_test_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        File('${tempDir.path}/pubspec.yaml').writeAsStringSync('name: test\n');
        final shorebirdYaml = File('${tempDir.path}/shorebird.yaml');

        const prodHardened = ToolchainSecurity(
          profile: SecurityProfile.hardened,
          toolchainId:
              'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          developmentExceptions: false,
          releaseRoot: 'AQID',
        );
        const prodDiversified = ToolchainSecurity(
          profile: SecurityProfile.hardenedDiversified,
          toolchainId:
              'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
          developmentExceptions: false,
          releaseRoot: 'AQID',
          diversificationProfileId:
              'sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
        );
        const devHardened = ToolchainSecurity(
          profile: SecurityProfile.hardened,
          toolchainId:
              'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          developmentExceptions: true,
          releaseRoot: 'AQID',
        );

        void runCheck(ToolchainSecurity toolchain) {
          IOOverrides.runZoned(
            () => runScoped(
              () => assertV3SourceUpdateServiceTrust(
                loadToolchain: () => toolchain,
              ),
              values: {
                shorebirdEnvRef.overrideWith(
                  () => ShorebirdEnv(flutterProjectRootOverride: tempDir.path),
                ),
              },
            ),
            getCurrentDirectory: () => tempDir,
          );
        }

        shorebirdYaml.writeAsStringSync(
          'app_id: app\n'
          'base_url: https://updates.example.com\n'
          'selection_protocol: 3\n'
          'update_service_spki_pins: $pinA,$pinB\n',
        );
        expect(() => runCheck(prodHardened), returnsNormally);
        expect(() => runCheck(prodDiversified), returnsNormally);
        expect(
          () => runCheck(devHardened),
          throwsA(isA<SelectionV3Exception>()),
        );
        expect(
          () => runCheck(ToolchainSecurity.legacyToolchain),
          throwsA(isA<SelectionV3Exception>()),
        );

        for (final badSource in <String>[
          'app_id: app\nbase_url: https://updates.example.com\nselection_protocol: 3\nupdate_service_spki_pins: $pinA\n',
          'app_id: app\nbase_url: https://updates.example.com\nselection_protocol: 3\nupdate_service_spki_pins: $pinA,$pinA\n',
          'app_id: app\nbase_url: http://updates.example.com\nselection_protocol: 3\nupdate_service_spki_pins: $pinA,$pinB\n',
          'app_id: app\nbase_url: https://updates.example.com\nselection_protocol: 2\nupdate_service_spki_pins: $pinA,$pinB\n',
        ]) {
          shorebirdYaml.writeAsStringSync(badSource);
          expect(
            () => runCheck(prodHardened),
            throwsA(isA<SelectionV3Exception>()),
            reason: badSource,
          );
        }
      },
    );
  });
}
