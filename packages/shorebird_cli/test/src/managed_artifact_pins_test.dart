import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:test/test.dart';

import 'helpers.dart';

String digest(String value) => sha256.convert(utf8.encode(value)).toString();

class _ClaimedAppleEnv extends ShorebirdEnv {
  const _ClaimedAppleEnv();

  @override
  bool get hasProtectedMacosInterpreter => true;
}

void main() {
  useTempWorkingDirectory();
  test('an Apple install claim gates both selected SDK launchers', () {
    final root = Directory(p.absolute('managed'));
    void file(String name, String contents) {
      File(p.join(root.path, name))
        ..createSync(recursive: true)
        ..writeAsStringSync(contents);
    }

    const revision = 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
    file('bin/internal/flutter.version', revision);
    file(
      'bin/internal/toolchain_security.json',
      jsonEncode({
        'schema': 'open-shorebird.toolchain-security',
        'contract_version': 2,
        'security_profile': 'hardened',
        'toolchain_id': 'sha256:${'a' * 64}',
        'development_exceptions': false,
        'release_root': 'cm9vdA==',
        'min_delegations_version': 2,
      }),
    );
    final platform = TestNativePlatform(
      operatingSystem: 'macos',
      script: Uri.file(p.join(root.path, 'bin', 'cache', 'shorebird.snapshot')),
    );
    final overrides = {platformRef.overrideWith(() => platform)};
    const env = ShorebirdEnv();
    final flutter = runScoped(() => env.flutterBinaryFile, values: overrides);
    expect(flutter.existsSync(), isFalse);
    expect(flutter.path, p.join(root.path, 'flutter', 'bin', 'flutter'));
    expect(
      runScoped(() => env.dartBinaryFile.path, values: overrides),
      p.join(root.path, 'flutter', 'bin', 'dart'),
    );
    file(
      '.shorebird-install/cache-authority.json',
      '{"layout":"shorebird-apple-immutable-v1"}',
    );
    final invalid = throwsA(isA<ToolchainSecurityException>());
    expect(
      () => runScoped(() => env.flutterBinaryFile, values: overrides),
      invalid,
    );
    File(
      p.join(root.path, '.shorebird-install/cache-authority.json'),
    ).deleteSync();
    final version = File(p.join(root.path, 'bin/internal/flutter.version'))
      ..deleteSync();
    expect(
      runScoped(() => env.shorebirdRoot.path, values: overrides),
      root.path,
    );
    version.writeAsStringSync(revision);
    File(
      p.join(root.path, 'bin/internal/toolchain_security.json'),
    ).deleteSync();
    expect(
      () => runScoped(() => env.dartBinaryFile, values: overrides),
      invalid,
    );
    // The launcher checks the installed pins even if the public getter
    // reports a protected interpreter.
    const claimed = _ClaimedAppleEnv();
    expect(
      () => runScoped(() => claimed.dartBinaryFile, values: overrides),
      invalid,
    );
    expect(
      () => runScoped(() => claimed.flutterBinaryFile, values: overrides),
      invalid,
    );
  });

  test('v3 catalog selection requires protected local P4 metadata', () {
    const host = 'darwin-arm64';
    const scopeName = 'darwin-arm64-android-arm64-native-runtime';
    final hex = 'a' * 64;
    final id = 'sha256:$hex';
    final engine = 'b' * 40;
    final upstream = 'c' * 40;
    final dart = 'd' * 40;
    final root = Directory(p.absolute(hex, host));
    final inventory = <String>[];
    void file(String name, String contents) {
      File(p.join(root.path, name))
        ..createSync(recursive: true)
        ..writeAsStringSync(contents);
      inventory.add(
        'F\t${utf8.encode(contents).length}\t${digest(contents)}\t$name',
      );
    }

    file('bin/internal/flutter.version', 'e' * 40);
    file(
      'bin/internal/toolchain_security.json',
      jsonEncode({
        'schema': 'open-shorebird.toolchain-security',
        'contract_version': 2,
        'security_profile': 'hardened',
        'toolchain_id': id,
        'development_exceptions': false,
        'release_root': 'cm9vdA==',
        'min_delegations_version': 2,
      }),
    );
    final catalogSha = digest('catalog');
    final selected = jsonEncode({
      'toolchain_id': id,
      'catalog_sha256': catalogSha,
      'release_root': 'cm9vdA==',
      'min_delegations_version': 2,
      'engine_revision': engine,
      'upstream_engine_revision': upstream,
      'dart_sdk_revision': dart,
    });
    final scope = jsonEncode({
      'catalog_sha256': catalogSha,
      'contract_version': 1,
      'diversification_profile_id': null,
      'execution': 'native',
      'host': host,
      'producer_record_sha256': digest('record'),
      'provenance': 'locally-controlled-build',
      'release_trust_sha256': digest('release trust'),
      'schema': 'open-shorebird.p4-local-producer-scope',
      'scope': scopeName,
      'security_profile': 'hardened',
      'selection_sha256': digest(selected),
      'signer_policy_sha256': digest('signer policy'),
      'target': 'android-arm64',
      'toolchain_id': id,
    });
    file('bin/internal/shorebird_dart_sdk.pins', '''
schema open-shorebird.dart-sdk-lock
contract_version 3
engine_revision $engine
dart_sdk_revision $dart
upstream_engine_revision $upstream
toolchain_id $id
security_profile hardened
diversification_profile_id none
catalog_sha256 $catalogSha
local_scope $scopeName
local_scope_sha256 ${digest(scope)}
asset dart-sdk-$host.zip ${digest('archive')} 7 ${digest('index')} 5
''');
    final platform = TestNativePlatform(
      script: Uri.file(
        p.join(root.path, 'bin', 'cache', 'shorebird.snapshot'),
      ),
    );
    String? read() => runScoped(
      () => const ShorebirdEnv().artifactCatalogSha256,
      values: {platformRef.overrideWith(() => platform)},
    );
    bool androidScope() => runScoped(
      () => const ShorebirdEnv().hasProtectedAndroidRuntime,
      values: {platformRef.overrideWith(() => platform)},
    );
    final invalid = throwsA(isA<ToolchainSecurityException>());
    expect(read, invalid);
    expect(androidScope, invalid);
    file('bin/internal/shorebird_install.tsv', '$id\t$host\n');
    file('bin/internal/artifact-catalog.v4.json', 'catalog');
    file('bin/internal/shorebird_artifact_trust.json', 'signer policy');
    file('bin/internal/shorebird_release_trust.json', 'release trust');
    file('.shorebird-install/local-scope.json', scope);
    file('.shorebird-install/selection.json', selected);
    file('.shorebird-install/p4-local-producer-record.json', 'record');
    file('.shorebird-install/members.tsv', '${inventory.join('\n')}\n');
    if (Abi.current() != Abi.macosArm64) {
      expect(read, invalid);
      expect(androidScope, invalid);
    } else {
      expect(read(), catalogSha);
      expect(androidScope(), isTrue);
      file('bin/internal/artifact-catalog.v4.json', 'modified');
      expect(read, invalid);
      expect(androidScope, invalid);
    }
  });
}
