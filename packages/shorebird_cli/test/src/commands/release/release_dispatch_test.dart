import 'package:args/command_runner.dart';
import 'package:mocktail/mocktail.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/commands/patch/patch_command.dart';
import 'package:shorebird_cli/src/commands/release/release_command.dart';
import 'package:shorebird_cli/src/commands/release/release_finalize_command.dart';
import 'package:shorebird_cli/src/commands/release/release_package_verify_command.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';

import '../../helpers.dart';
import '../../mocks.dart';

class _Release extends ReleaseCommand {
  List<String>? dispatched;
  @override
  Future<int> run() async {
    dispatched = results.rest;
    return 17;
  }
}

class _Finalize extends ReleaseFinalizeCommand {
  List<String>? arches;
  @override
  Future<int> run() async {
    arches = results['arch'] as List<String>;
    return 23;
  }
}

class _Patch extends PatchCommand {
  List<String>? forwarded;
  @override
  Future<int> run() async {
    forwarded = results.forwardedArgs;
    return 29;
  }
}

class _FinalizePreflight extends ReleaseFinalizeCommand {
  @override
  Future<({String appId, int? errorCode})> resolveAppId() => throw StateError(
    'app or credentials accessed before transport preflight',
  );
}

void main() {
  useTempWorkingDirectory();
  for (final (endpoint, api, auth) in [
    ('API', 'http://127.0.0.1:1234', 'https://auth.example'),
    ('authentication service', 'https://api.example', 'http://127.0.0.1:1234'),
  ]) {
    test('finalize rejects a plaintext $endpoint before app lookup', () async {
      final env = MockShorebirdEnv();
      final logger = MockShorebirdLogger();
      when(() => env.hostedUri).thenReturn(Uri.parse(api));
      when(() => env.authServiceUri).thenReturn(Uri.parse(auth));
      final runner = CommandRunner<int>('shorebird', 'test')
        ..addCommand(_FinalizePreflight());
      await expectLater(
        runScoped(
          () => runner.run([
            'release-finalize',
            '--platform=linux',
            '--release-version=1.0.0+1',
            '--arch=x86_64',
            '--patch-group=stable',
          ]),
          values: {
            shorebirdEnvRef.overrideWith(() => env),
            loggerRef.overrideWith(() => logger),
          },
        ),
        throwsA(
          isA<PreconditionFailedExit>().having(
            (e) => e.failure.message,
            'message',
            contains('The publication $endpoint needs an HTTPS URL'),
          ),
        ),
      );
    });
  }

  test('offline raw YAML verifier explicitly refuses JSON mode', () async {
    final command = ReleasePackageVerifyCommand()
      ..testRunner = ShorebirdCliCommandRunner();
    await expectLater(
      runScoped(command.run, values: {isJsonModeRef.overrideWith(() => true)}),
      throwsA(
        isA<UsageException>().having(
          (e) => e.message,
          'message',
          contains('Remove --json'),
        ),
      ),
    );
  });

  for (final (platform, component) in [
    (ReleasePlatform.android, 'module.aar'),
    (ReleasePlatform.ios, 'App.xcframework'),
    (ReleasePlatform.ios, 'Runner.xcarchive'),
  ]) {
    test('cannot admit $component as a component consumer', () async {
      await expectLater(
        verifyV3FinishedHost(
          path: component,
          platform: platform,
          scopes: const [],
          manifestDigest: 'unused',
          yaml: const [],
          component: true,
        ),
        throwsA(
          isA<SelectionV3Exception>().having(
            (e) => e.code,
            'code',
            'scope_mismatch',
          ),
        ),
      );
    });
  }

  test(
    'compares verified snapshot evidence without reopening the host',
    () async {
      final builder = MockArtifactBuilder();
      const path = 'removed-after-verification.apk';
      final manifest = 'a' * 64;
      const compiledYaml = <int>[1, 2, 3];
      final scope = ReleaseSelectionScope(
        appId: '00000000-0000-4000-8000-000000000001',
        releaseVersion: '1.0.0+1',
        platform: 'android',
        arch: 'aarch64',
        baseArtifactHash: 'b' * 64,
        hostAbiHash: null,
        runtimeProfile: 'native-aot',
      );
      final target = <String, Object?>{
        'manifest_sha256': manifest,
        'compiled_yaml_sha256': selectionV3Digest(compiledYaml),
        'scope': scope.toJson(),
        'baseline_sha256': scope.baseArtifactHash,
      };
      var report = <String, Object?>{
        'publication_targets': [target],
      };
      when(
        () => builder.verifyHardenedArtifact(
          artifactPath: path,
          platform: 'android',
          recordManifests: [manifest],
          stage: 'final-host',
          targetArches: ['aarch64'],
        ),
      ).thenAnswer((_) async => report);
      Future<void> verifyHost() => runScoped(
        () => verifyV3FinishedHost(
          path: path,
          platform: ReleasePlatform.android,
          scopes: [scope],
          manifestDigest: manifest,
          yaml: compiledYaml,
        ),
        values: {artifactBuilderRef.overrideWith(() => builder)},
      );

      await verifyHost();
      for (final key in target.keys) {
        report = {
          'publication_targets': [
            {...target}..remove(key),
          ],
        };
        await expectLater(verifyHost(), throwsA(isA<SelectionV3Exception>()));
        report = {
          'publication_targets': [
            {
              ...target,
              key: key == 'scope'
                  ? {...scope.toJson(), 'arch': 'x86_64'}
                  : 'c' * 64,
            },
          ],
        };
        await expectLater(verifyHost(), throwsA(isA<SelectionV3Exception>()));
      }
      report = {};
      await expectLater(verifyHost(), throwsA(isA<SelectionV3Exception>()));
    },
  );

  test(
    'actual CommandRunner forwards explicit macOS x64 release and patch',
    () async {
      final release = _Release();
      final patch = _Patch();
      final runner = CommandRunner<int>('shorebird', 'test')
        ..addCommand(release)
        ..addCommand(patch);
      expect(
        await runner.run([
          'release',
          'macos',
          '--',
          '--target-platform=darwin-x64',
        ]),
        17,
      );
      expect(release.results.forwardedArgs, ['--target-platform=darwin-x64']);
      expect(
        await runner.run([
          'patch',
          'macos',
          '--release-version=1.0.0+1',
          '--variant=pro',
          '--',
          '--target-platform=darwin-x64',
        ]),
        29,
      );
      expect(patch.forwarded, ['--target-platform=darwin-x64']);
      expect(patch.results['variant'], 'pro');
    },
  );

  test(
    'actual CommandRunner dispatch preserves positional release platforms',
    () async {
      final release = _Release();
      final runner = CommandRunner<int>('shorebird', 'test')
        ..addCommand(release)
        ..addCommand(_Finalize());
      expect(await runner.run(['release', 'android']), 17);
      expect(release.dispatched, ['android']);
    },
  );
  test('actual CommandRunner dispatch preserves release --platforms', () async {
    final release = _Release();
    final runner = CommandRunner<int>('shorebird', 'test')
      ..addCommand(release)
      ..addCommand(_Finalize());
    expect(await runner.run(['release', '--platforms=linux']), 17);
    expect(release.results['platforms'], ['linux']);
  });
  test(
    'actual CommandRunner dispatch accepts explicit finalize architecture set',
    () async {
      final finalize = _Finalize();
      final runner = CommandRunner<int>('shorebird', 'test')
        ..addCommand(_Release())
        ..addCommand(finalize);
      expect(
        await runner.run([
          'release-finalize',
          '--platform=linux',
          '--release-version=1.0.0+1',
          '--arch=x86_64,aarch64',
        ]),
        23,
      );
      expect(finalize.arches, ['x86_64', 'aarch64']);
    },
  );
}
