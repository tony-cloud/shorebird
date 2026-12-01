import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/code_signer.dart';
import 'package:shorebird_cli/src/commands/release/releaser.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/src/base/process.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:test/test.dart';

import '../../fixtures/native_selection.dart';
import '../../helpers.dart';
import '../../matchers.dart';
import '../../mocks.dart';

/// A minimal [Releaser] for testing the behavior every platform shares.
/// Platform tests only check that each releaser wires these helpers in.
class _TestReleaser extends Releaser {
  _TestReleaser({
    required super.argResults,
    this.releaseType = ReleaseType.linux,
    this.nativePackage,
    this.nativeArches = const [],
  }) : super(flavor: null, target: null);

  final File? nativePackage;
  final List<String> nativeArches;
  @override
  FileSystemEntity? get nativeSelectionPackage => nativePackage;
  @override
  List<String> get nativeSelectionArches => nativeArches;
  @override
  final ReleaseType releaseType;

  @override
  String get artifactDisplayName => 'Test app';

  @override
  String get supplementPlatformSubdir => 'test';

  @override
  String get supplementArtifactArch => 'test_supplement';

  @override
  String get postReleaseInstructions => '';

  @override
  Future<void> assertArgsAreValid() async {}

  @override
  Future<void> assertPreconditions() async {}

  @override
  Future<FileSystemEntity> buildReleaseArtifacts() async => Directory('');

  @override
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  }) async => '1.0.0';

  @override
  Future<void> uploadReleaseArtifacts({
    required Release release,
    required String appId,
  }) async {}
}

void main() {
  useTempWorkingDirectory();
  group(Releaser, () {
    const appId = 'test-app-id';
    const managedPem = 'managed-public-key-pem';
    const managedKeyBase64 = 'bWFuYWdlZA==';
    const signingKey = SigningKey(id: 7, publicKeyPem: managedPem);

    late ArgResults argResults;
    late ArtifactManager artifactManager;
    late ArtifactBuilder artifactBuilder;
    late CodePushClientWrapper codePushClientWrapper;
    late CodeSigner codeSigner;
    late Directory projectRoot;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late ShorebirdLogger logger;
    late _TestReleaser releaser;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          artifactManagerRef.overrideWith(() => artifactManager),
          artifactBuilderRef.overrideWith(() => artifactBuilder),
          codePushClientWrapperRef.overrideWith(() => codePushClientWrapper),
          codeSignerRef.overrideWith(() => codeSigner),
          loggerRef.overrideWith(() => logger),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
        },
      );
    }

    String obfuscationMapPath() =>
        p.join(projectRoot.path, 'build', 'shorebird', 'obfuscation_map.json');

    void setObfuscate({required bool enabled}) {
      when(() => argResults['obfuscate']).thenReturn(enabled);
      when(() => argResults.wasParsed('obfuscate')).thenReturn(enabled);
    }

    setUpAll(() {
      registerFallbackValue(ReleasePlatform.linux);
    });

    setUp(() {
      argResults = MockArgResults();
      artifactManager = MockArtifactManager();
      artifactBuilder = MockArtifactBuilder();
      codePushClientWrapper = MockCodePushClientWrapper();
      codeSigner = MockCodeSigner();
      projectRoot = Directory.systemTemp.createTempSync();
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();
      logger = MockShorebirdLogger();

      when(() => argResults.rest).thenReturn([]);
      when(() => argResults.wasParsed(any())).thenReturn(false);
      when(() => argResults['obfuscate']).thenReturn(false);
      when(
        () => shorebirdEnv.getShorebirdProjectRoot(),
      ).thenReturn(projectRoot);
      when(() => shorebirdEnv.flutterRevision).thenReturn('deadbeef');
      when(
        () => shorebirdEnv.getShorebirdYaml(),
      ).thenReturn(const ShorebirdYaml(appId: appId));
      when(
        () => codePushClientWrapper.getSigningKey(appId: any(named: 'appId')),
      ).thenAnswer((_) async => signingKey);
      when(
        () => codeSigner.base64PublicKeyFromPem(managedPem),
      ).thenReturn(managedKeyBase64);

      releaser = _TestReleaser(argResults: argResults);
    });

    group('assertReleaseVersionFlagNotProvided', () {
      test('returns normally when --release-version is not passed', () {
        expect(
          () => runWithOverrides(releaser.assertReleaseVersionFlagNotProvided),
          returnsNormally,
        );
      });

      test('logs error and exits with usage code when passed', () {
        when(() => argResults.wasParsed('release-version')).thenReturn(true);

        expect(
          () => runWithOverrides(releaser.assertReleaseVersionFlagNotProvided),
          exitsWithCode(ExitCode.usage),
        );
        verify(
          () => logger.err(
            '''
The "--release-version" flag is only supported for aar and ios-framework releases.

To change the version of this release, change your app's version in your pubspec.yaml.''',
          ),
        ).called(1);
      });
    });

    group('useObfuscation', () {
      test('is false by default', () {
        expect(releaser.useObfuscation, isFalse);
      });

      test('is true when --obfuscate is parsed', () {
        setObfuscate(enabled: true);
        expect(releaser.useObfuscation, isTrue);
      });

      test('is true when --obfuscate is forwarded after --', () {
        when(() => argResults.rest).thenReturn(['--obfuscate']);
        expect(releaser.useObfuscation, isTrue);
      });
    });

    group('ddMaxBytes', () {
      test('is null when the option is absent', () {
        when(() => argResults['dd-max-bytes']).thenReturn(null);
        expect(releaser.ddMaxBytes, isNull);
      });

      test('parses a positive value', () {
        when(() => argResults['dd-max-bytes']).thenReturn('10000');
        expect(releaser.ddMaxBytes, equals(10000));
      });

      test('is null for 0, negative, or malformed values', () {
        for (final value in ['0', '-1', 'abc']) {
          when(() => argResults['dd-max-bytes']).thenReturn(value);
          expect(releaser.ddMaxBytes, isNull, reason: value);
        }
      });
    });

    group('addSplitDebugInfoDefault', () {
      test('is a no-op without obfuscation', () {
        final buildArgs = <String>[];
        releaser.addSplitDebugInfoDefault(buildArgs);
        expect(buildArgs, isEmpty);
      });

      test('adds a default --split-debug-info when obfuscating', () {
        setObfuscate(enabled: true);
        final buildArgs = <String>[];
        releaser.addSplitDebugInfoDefault(buildArgs);
        expect(
          buildArgs,
          equals([
            '--split-debug-info=${p.join('build', 'shorebird', 'symbols')}',
          ]),
        );
      });

      test('preserves a user-provided --split-debug-info', () {
        setObfuscate(enabled: true);
        final buildArgs = ['--split-debug-info=my/symbols'];
        releaser.addSplitDebugInfoDefault(buildArgs);
        expect(buildArgs, equals(['--split-debug-info=my/symbols']));
      });
    });

    group('addObfuscationMapArgs', () {
      // Flutter PR https://github.com/flutter/flutter/pull/181275 (3.44)
      // moved libapp.so stripping responsibility from gen_snapshot to AGP on
      // Android. shouldPreStripLibappInGenSnapshot decides per platform and
      // Flutter revision; the releaser must honor its answer.
      void stubPreStrip({required bool preStrip}) {
        when(
          () => shorebirdFlutter.shouldPreStripLibappInGenSnapshot(
            platform: any(named: 'platform'),
            flutterRevision: any(named: 'flutterRevision'),
          ),
        ).thenAnswer((_) async => preStrip);
      }

      String saveMapArg() =>
          '--extra-gen-snapshot-options='
          '--save-obfuscation-map=${obfuscationMapPath()}';

      test('is a no-op when --obfuscate is not set', () async {
        final buildArgs = <String>[];
        await runWithOverrides(() => releaser.addObfuscationMapArgs(buildArgs));
        expect(buildArgs, isEmpty);
      });

      test('saves the obfuscation map and passes --strip', () async {
        setObfuscate(enabled: true);
        stubPreStrip(preStrip: true);

        final buildArgs = <String>[];
        await runWithOverrides(() => releaser.addObfuscationMapArgs(buildArgs));

        expect(
          buildArgs,
          equals([saveMapArg(), '--extra-gen-snapshot-options=--strip']),
        );
        expect(Directory(p.dirname(obfuscationMapPath())).existsSync(), isTrue);
        verify(
          () => shorebirdFlutter.shouldPreStripLibappInGenSnapshot(
            platform: ReleasePlatform.linux,
            flutterRevision: 'deadbeef',
          ),
        ).called(1);
      });

      test('omits --strip when the platform strips libapp.so itself', () async {
        setObfuscate(enabled: true);
        stubPreStrip(preStrip: false);

        final buildArgs = <String>[];
        await runWithOverrides(() => releaser.addObfuscationMapArgs(buildArgs));

        expect(buildArgs, equals([saveMapArg()]));
      });
    });

    group('resolvePatchSigningKey', () {
      test('embeds the managed key by default', () async {
        when(
          () => argResults[CommonArguments.patchSigningArg.name],
        ).thenReturn(true);

        final key = await runWithOverrides(releaser.resolvePatchSigningKey);

        expect(key, equals(managedKeyBase64));
        expect(
          releaser.signing,
          equals(
            const ArtifactSigningRequest(
              mode: ReleaseSigningMode.managed,
              keyId: 7,
            ),
          ),
        );
        verify(
          () => codePushClientWrapper.getSigningKey(appId: appId),
        ).called(1);
      });

      test(
        'suggests checking access when the managed key fetch fails',
        () async {
          when(
            () => argResults[CommonArguments.patchSigningArg.name],
          ).thenReturn(true);
          when(
            () => codePushClientWrapper.getSigningKey(appId: appId),
          ).thenThrow(ProcessExit(ExitCode.software.code));

          await expectLater(
            runWithOverrides(releaser.resolvePatchSigningKey),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => logger.info(
              'Confirm managed signing is enabled for this app and that your '
              'account can access its signing key, then retry the release.',
            ),
          ).called(1);
        },
      );

      test('embeds no key with --no-patch-signing', () async {
        when(
          () => argResults[CommonArguments.patchSigningArg.name],
        ).thenReturn(false);
        final key = await runWithOverrides(releaser.resolvePatchSigningKey);

        expect(key, isNull);
        expect(
          releaser.signing,
          equals(
            const ArtifactSigningRequest(mode: ReleaseSigningMode.unsigned),
          ),
        );
        verifyNever(
          () => codePushClientWrapper.getSigningKey(appId: any(named: 'appId')),
        );
      });

      test('embeds the customer key from --public-key-path', () async {
        final publicKeyFile = File(p.join(projectRoot.path, 'public.pem'))
          ..writeAsStringSync('customer-pem');
        when(
          () => argResults[CommonArguments.publicKeyArg.name],
        ).thenReturn(publicKeyFile.path);
        when(
          () => codeSigner.canonicalPublicKeyPem('customer-pem'),
        ).thenReturn('customer-pem');
        when(
          () => codeSigner.base64PublicKeyFromPem('customer-pem'),
        ).thenReturn('Y3VzdG9tZXI=');

        final key = await runWithOverrides(releaser.resolvePatchSigningKey);

        expect(key, equals('Y3VzdG9tZXI='));
        expect(
          releaser.signing,
          equals(
            const ArtifactSigningRequest(mode: ReleaseSigningMode.customer),
          ),
        );
        verifyNever(
          () => codePushClientWrapper.getSigningKey(appId: any(named: 'appId')),
        );
      });
    });

    group('runReleaseBuild', () {
      setUp(() {
        when(() => argResults.rest).thenReturn(['--dart-define=FOO=bar']);
        when(
          () => shorebirdFlutter.shouldPreStripLibappInGenSnapshot(
            platform: any(named: 'platform'),
            flutterRevision: any(named: 'flutterRevision'),
          ),
        ).thenAnswer((_) async => true);
      });

      for (final mutated in [false, true]) {
        test(
          'native two-pass rejects mutated=$mutated sealed AOT '
          'and cleans private inputs',
          () async {
            when(
              () => argResults[CommonArguments.patchSigningArg.name],
            ).thenReturn(true);
            final file = File(p.join(projectRoot.path, 'release.aab'));
            releaser = _TestReleaser(
              argResults: argResults,
              releaseType: ReleaseType.android,
              nativePackage: file,
              nativeArches: ['arm', 'aarch64', 'x86_64'],
            );
            when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
              const ShorebirdYaml(
                appId: nativeAppId,
                selectionProtocol: 2,
                aotPatchAppBuildId: nativeVersion,
              ),
            );
            var environment = <String, String>{'EXISTING': 'preserved'};
            when(
              () => artifactBuilder.iosInterpreterBuildEnvironment,
            ).thenAnswer((_) => environment);
            when(
              () => artifactBuilder.iosInterpreterBuildEnvironment = any(),
            ).thenAnswer((invocation) {
              return environment =
                  invocation.positionalArguments.single as Map<String, String>;
            });
            final modes = <String>[];
            String? privatePath;
            Future<int> build(List<String> _, String? publicKey) async {
              final manifest = File(
                environment['SHOREBIRD_NATIVE_SELECTION_MANIFEST']!,
              );
              privatePath = manifest.parent.path;
              final input =
                  jsonDecode(manifest.readAsStringSync())
                      as Map<String, dynamic>;
              modes.add(input['mode'] as String);
              expect(input['arches'], ['arm', 'aarch64', 'x86_64']);
              final libraries = {
                for (final arch in ['arm', 'aarch64', 'x86_64'])
                  arch: nativeElf(
                    arch,
                    content: modes.length == 2 && mutated ? 2 : 1,
                  ),
              };
              final scopes = <String, ReleaseSelectionScope>{};
              for (final entry in input['entries'] as List) {
                final object = entry as Map<String, dynamic>;
                final scope = ReleaseSelectionScope.fromJson(
                  object['scope'] as Map<String, dynamic>,
                );
                scopes[scope.arch] = scope;
                expect(
                  File(
                    object['original_baseline_path'] as String,
                  ).readAsBytesSync(),
                  nativeElf(scope.arch),
                );
              }
              nativePackage(
                file.path,
                libraries: libraries,
                scopes: scopes.isEmpty ? null : scopes,
                omitScopes: modes.length == 1,
                policy: {'patch_public_key': publicKey},
              );
              return modes.length;
            }

            if (mutated) {
              await expectLater(
                () => runWithOverrides(() => releaser.runReleaseBuild(build)),
                throwsA(isA<ArtifactBuildException>()),
              );
            } else {
              expect(
                await runWithOverrides(() => releaser.runReleaseBuild(build)),
                2,
              );
            }
            expect(modes, ['measure', 'sealed']);
            expect(environment, {'EXISTING': 'preserved'});
            expect(Directory(privatePath!).existsSync(), isFalse);
            verify(
              () => codePushClientWrapper.getSigningKey(appId: nativeAppId),
            ).called(1);
          },
        );
      }

      const refreshedDefines = [
        'FOO=bar',
        'FLUTTER_VERSION=3.45.0-0.0.pre.708',
        'FLUTTER_CHANNEL=stable',
        'FLUTTER_FRAMEWORK_REVISION=05484abcde',
        'FLUTTER_DART_VERSION=3.13.0 (build 0a)',
      ];

      for (final structural in [false, true]) {
        test(
          'seals structural=$structural baseline policy and supplement',
          () async {
            releaser = _TestReleaser(
              argResults: argResults,
              releaseType: ReleaseType.ios,
            );
            when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
              ShorebirdYaml(
                appId: appId,
                aotPatchRuntimeMode: 'dart-bytecode-interpreter',
                aotPatchStructuralUpdates: structural,
                aotPatchBaseFlavorId: 'free',
                aotPatchBaseLicenseType: 'free',
                aotPatchKeyId: 'app-key-id',
              ),
            );
            when(
              () => shorebirdEnv.shorebirdEngineRevision,
            ).thenReturn('pinned-sdk');
            when(() => shorebirdEnv.flutterDirectory).thenReturn(projectRoot);
            final versionFile =
                File(
                    p.join(
                      projectRoot.path,
                      'bin',
                      'cache',
                      'flutter.version.json',
                    ),
                  )
                  ..createSync(recursive: true)
                  ..writeAsStringSync(
                    jsonEncode({'frameworkVersion': '3.45.0-0.0.pre.704'}),
                  );
            when(() => shorebirdFlutter.refreshVersionMetadata()).thenAnswer(
              (_) async {
                versionFile.writeAsStringSync(
                  jsonEncode({
                    'frameworkVersion': '3.45.0-0.0.pre.708',
                    'channel': 'stable',
                    'frameworkRevision': '05484abcdef123',
                    'dartSdkVersion': '3.13.0 (build 0a)',
                  }),
                );
              },
            );
            when(() => shorebirdFlutter.getConfig()).thenReturn({});
            when(
              () => artifactBuilder.iosInterpreterBuildEnvironment,
            ).thenReturn({});
            File(p.join(projectRoot.path, 'lib', 'main.dart'))
              ..createSync(recursive: true)
              ..writeAsStringSync('void main() {}');
            when(
              () => artifactBuilder.buildDartBytecodeSnapshot(
                inputFilePath: any(named: 'inputFilePath'),
                outFilePath: any(named: 'outFilePath'),
                packageConfigPath: any(named: 'packageConfigPath'),
                dartDefines: any(named: 'dartDefines'),
                experiments: any(named: 'experiments'),
                patchBasePath: any(named: 'patchBasePath'),
                structuralUpdates: any(named: 'structuralUpdates'),
              ),
            ).thenAnswer(
              (invocation) async =>
                  File(invocation.namedArguments[#outFilePath] as String)
                    ..writeAsBytesSync([1, 2, 3]),
            );
            await runWithOverrides(
              () => releaser.runReleaseBuild((_, _) async {
                // A later tool invocation must not change manifest inputs.
                versionFile.writeAsStringSync(
                  jsonEncode({'frameworkVersion': '3.45.0-0.0.pre.999'}),
                );
                // Flutter may recreate its supplement output during the build.
                Directory(
                  p.join(projectRoot.path, 'build', 'test', 'shorebird'),
                ).createSync(recursive: true);
                return 'sealed app';
              }),
            );
            final supplement = Directory(
              p.join(projectRoot.path, 'build', 'test', 'shorebird'),
            );
            expect(
              File(
                p.join(supplement.path, 'baseline.bytecode'),
              ).readAsBytesSync(),
              [1, 2, 3],
            );
            final manifest =
                jsonDecode(
                      File(
                        p.join(supplement.path, 'baseline.json'),
                      ).readAsStringSync(),
                    )
                    as Map;
            final measured = sha256.convert([1, 2, 3]).toString();
            expect(manifest['base_snapshot_hash'], measured);
            expect(manifest['structural_updates'], structural);
            expect(manifest['dart_defines'], refreshedDefines);
            expect(
              manifest['defines_sha256'],
              sha256
                  .convert(utf8.encode(jsonEncode(refreshedDefines)))
                  .toString(),
            );
            verify(() => shorebirdFlutter.refreshVersionMetadata()).called(1);
            verify(
              () => artifactBuilder.buildDartBytecodeSnapshot(
                inputFilePath: any(named: 'inputFilePath'),
                outFilePath: any(named: 'outFilePath'),
                packageConfigPath: any(named: 'packageConfigPath'),
                dartDefines: refreshedDefines,
                experiments: any(named: 'experiments'),
                structuralUpdates: structural,
              ),
            ).called(1);
            expect(manifest['sdk_hash'], 'pinned-sdk');
            verify(
              () => artifactBuilder.iosInterpreterBuildEnvironment = {
                'SHOREBIRD_AOT_BASE_SNAPSHOT_HASH': measured,
                'SHOREBIRD_AOT_PATCH_SDK_HASH': 'pinned-sdk',
              },
            ).called(1);
            verify(
              () => artifactBuilder.iosInterpreterBuildEnvironment =
                  <String, String>{},
            ).called(1);
          },
        );
      }

      test('builds with the forwarded args and returns the result', () async {
        List<String>? receivedArgs;
        final result = await runWithOverrides(
          () => releaser.runReleaseBuild((buildArgs, base64PublicKey) async {
            receivedArgs = buildArgs;
            expect(base64PublicKey, isNull);
            return 'built';
          }),
        );

        expect(result, equals('built'));
        expect(receivedArgs, equals(['--dart-define=FOO=bar']));
      });

      group('when managed signing is required (hardened)', () {
        setUp(() => releaser.requireManagedSigning = true);

        test('builds with the managed key', () async {
          when(
            () => argResults[CommonArguments.patchSigningArg.name],
          ).thenReturn(true);
          String? embedded;
          await runWithOverrides(
            () => releaser.runReleaseBuild((_, base64PublicKey) async {
              embedded = base64PublicKey;
            }),
          );
          expect(embedded, managedKeyBase64);
        });

        test('fails closed without a key', () async {
          var built = false;
          await expectLater(
            runWithOverrides(
              () => releaser.runReleaseBuild((_, _) async => built = true),
            ),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                contains('resolved no key'),
              ),
            ),
          );
          expect(built, isFalse);
        });

        test('fails closed with a customer key', () async {
          final publicKeyFile = File(p.join(projectRoot.path, 'public.pem'))
            ..writeAsStringSync('customer-pem');
          when(
            () => argResults[CommonArguments.publicKeyArg.name],
          ).thenReturn(publicKeyFile.path);
          when(
            () => codeSigner.canonicalPublicKeyPem('customer-pem'),
          ).thenReturn('customer-pem');
          when(
            () => codeSigner.base64PublicKeyFromPem('customer-pem'),
          ).thenReturn('Y3VzdG9tZXI=');
          var built = false;
          await expectLater(
            runWithOverrides(
              () => releaser.runReleaseBuild((_, _) async => built = true),
            ),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                contains('resolved a customer key'),
              ),
            ),
          );
          expect(built, isFalse);
        });
      });

      test(
        'adds the split-debug-info and obfuscation map args, then verifies '
        'the map the build saved',
        () async {
          setObfuscate(enabled: true);
          List<String>? receivedArgs;
          final saveMapArg =
              '--extra-gen-snapshot-options='
              '--save-obfuscation-map=${obfuscationMapPath()}';

          await runWithOverrides(
            () => releaser.runReleaseBuild((buildArgs, _) async {
              receivedArgs = buildArgs;
              File(obfuscationMapPath()).createSync(recursive: true);
            }),
          );

          expect(
            receivedArgs,
            equals([
              '--dart-define=FOO=bar',
              '--obfuscate',
              '--split-debug-info=${p.join('build', 'shorebird', 'symbols')}',
              saveMapArg,
              '--extra-gen-snapshot-options=--strip',
            ]),
          );
          verify(
            () => logger.detail(
              'Obfuscation map saved to ${obfuscationMapPath()}',
            ),
          ).called(1);
        },
      );

      test(
        'deletes the supplement directory before building, leaving the rest '
        'of the build directory alone',
        () async {
          final buildDir = Directory(p.join(projectRoot.path, 'build'));
          final supplementDir = Directory(
            p.join(buildDir.path, 'test', 'shorebird'),
          );
          File(p.join(supplementDir.path, 'App.ct.link'))
            ..createSync(recursive: true)
            ..writeAsStringSync('stale');
          final siblingFile = File(p.join(buildDir.path, 'test', 'output'))
            ..writeAsStringSync('keep');
          final sharedFile = File(
            p.join(buildDir.path, 'shorebird', 'obfuscation_map.json'),
          )..createSync(recursive: true);

          bool? supplementExistedDuringBuild;
          await runWithOverrides(
            () => releaser.runReleaseBuild((_, _) async {
              supplementExistedDuringBuild = supplementDir.existsSync();
            }),
          );

          expect(supplementExistedDuringBuild, isFalse);
          expect(siblingFile.existsSync(), isTrue);
          expect(sharedFile.existsSync(), isTrue);
        },
      );

      test('builds normally when there is no supplement directory', () async {
        await expectLater(
          runWithOverrides(
            () => releaser.runReleaseBuild((_, _) async => 'built'),
          ),
          completion(equals('built')),
        );
      });

      test('exits after the build when it saved no obfuscation map', () async {
        setObfuscate(enabled: true);
        var built = false;

        await expectLater(
          () => runWithOverrides(
            () => releaser.runReleaseBuild((_, _) async => built = true),
          ),
          exitsWithCode(ExitCode.software),
        );
        expect(built, isTrue);
      });
    });

    group('verifyObfuscationMap', () {
      test('is a no-op without obfuscation', () {
        expect(
          () => runWithOverrides(releaser.verifyObfuscationMap),
          returnsNormally,
        );
        verifyNever(() => logger.err(any()));
      });

      test('logs the map location when the map was generated', () {
        setObfuscate(enabled: true);
        File(obfuscationMapPath()).createSync(recursive: true);

        runWithOverrides(releaser.verifyObfuscationMap);

        verify(
          () =>
              logger.detail('Obfuscation map saved to ${obfuscationMapPath()}'),
        ).called(1);
      });

      test('logs error and exits when the map was not generated', () {
        setObfuscate(enabled: true);

        expect(
          () => runWithOverrides(releaser.verifyObfuscationMap),
          exitsWithCode(ExitCode.software),
        );
        verify(
          () => logger.err(
            any(
              that: contains(
                'Obfuscation was enabled but the obfuscation map was not',
              ),
            ),
          ),
        ).called(1);
      });
    });

    group('assembleSupplementDirectory', () {
      late Directory supplementDir;

      setUp(() {
        supplementDir = Directory(
          p.join(projectRoot.path, 'build', 'test', 'shorebird'),
        )..createSync(recursive: true);

        when(
          () => artifactManager.getReleaseSupplementDirectory(
            platformSubdir: any(named: 'platformSubdir'),
            create: any(named: 'create'),
          ),
        ).thenAnswer((invocation) {
          final create =
              invocation.namedArguments[const Symbol('create')] as bool;
          if (!supplementDir.existsSync() && create) {
            supplementDir.createSync(recursive: true);
          }
          return supplementDir.existsSync() ? supplementDir : null;
        });
      });

      test('copies the obfuscation map into the supplement directory', () {
        setObfuscate(enabled: true);
        File(obfuscationMapPath())
          ..createSync(recursive: true)
          ..writeAsStringSync('{"key": "value"}');

        final result = runWithOverrides(releaser.assembleSupplementDirectory);

        expect(result?.path, equals(supplementDir.path));
        final mapInSupplement = File(
          p.join(supplementDir.path, 'obfuscation_map.json'),
        );
        expect(mapInSupplement.readAsStringSync(), '{"key": "value"}');
        verify(
          () => artifactManager.getReleaseSupplementDirectory(
            platformSubdir: 'test',
            create: true,
          ),
        ).called(1);
      });

      test('returns null when there is no supplement directory', () {
        supplementDir.deleteSync(recursive: true);

        final result = runWithOverrides(releaser.assembleSupplementDirectory);

        expect(result, isNull);
      });

      test('removes a stale obfuscation map and returns null', () {
        File(p.join(supplementDir.path, 'obfuscation_map.json'))
          ..createSync(recursive: true)
          ..writeAsStringSync('{"stale": true}');

        final result = runWithOverrides(releaser.assembleSupplementDirectory);

        expect(result, isNull);
        expect(
          File(p.join(supplementDir.path, 'obfuscation_map.json')).existsSync(),
          isFalse,
        );
        verify(
          () => logger.detail(
            any(that: contains('Removing stale obfuscation map')),
          ),
        ).called(1);
      });
    });

    group('uploadSupplementArtifact', () {
      setUp(() {
        when(
          () => codePushClientWrapper.createSupplementReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            platform: any(named: 'platform'),
            supplementDirectoryPath: any(named: 'supplementDirectoryPath'),
            arch: any(named: 'arch'),
            signing: any(named: 'signing'),
          ),
        ).thenAnswer((_) async {});
      });

      test('uploads nothing when there is no supplement', () async {
        when(
          () => artifactManager.getReleaseSupplementDirectory(
            platformSubdir: any(named: 'platformSubdir'),
            create: any(named: 'create'),
          ),
        ).thenReturn(null);

        await runWithOverrides(
          () => releaser.uploadSupplementArtifact(appId: 'app', releaseId: 1),
        );

        verifyNever(
          () => codePushClientWrapper.createSupplementReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            platform: any(named: 'platform'),
            supplementDirectoryPath: any(named: 'supplementDirectoryPath'),
            arch: any(named: 'arch'),
          ),
        );
      });

      test(
        'binds baseline manifest to actual published release identity',
        () async {
          final supplement = Directory(
            p.join(projectRoot.path, 'build', 'test', 'shorebird'),
          )..createSync(recursive: true);
          final manifest = File(p.join(supplement.path, 'baseline.json'))
            ..writeAsStringSync('{"version":1}');
          when(
            () => artifactManager.getReleaseSupplementDirectory(
              platformSubdir: any(named: 'platformSubdir'),
              create: any(named: 'create'),
            ),
          ).thenReturn(supplement);
          await runWithOverrides(
            () => releaser.uploadSupplementArtifact(
              appId: 'app',
              releaseId: 42,
              releaseVersion: '2.0.0+3',
            ),
          );
          final policy = jsonDecode(manifest.readAsStringSync()) as Map;
          expect(policy['release_id'], 42);
          expect(policy['app_build_id'], '2.0.0+3');
        },
      );

      test('uploads the supplement directory when there is one', () async {
        setObfuscate(enabled: true);
        File(obfuscationMapPath()).createSync(recursive: true);
        final supplementDir = Directory(
          p.join(projectRoot.path, 'build', 'test', 'shorebird'),
        )..createSync(recursive: true);
        when(
          () => artifactManager.getReleaseSupplementDirectory(
            platformSubdir: any(named: 'platformSubdir'),
            create: any(named: 'create'),
          ),
        ).thenReturn(supplementDir);
        const signing = ArtifactSigningRequest(
          mode: ReleaseSigningMode.managed,
          keyId: 7,
        );
        releaser.signing = signing;

        await runWithOverrides(
          () => releaser.uploadSupplementArtifact(appId: 'app', releaseId: 1),
        );

        verify(
          () => codePushClientWrapper.createSupplementReleaseArtifact(
            appId: 'app',
            releaseId: 1,
            platform: ReleasePlatform.linux,
            supplementDirectoryPath: supplementDir.path,
            arch: 'test_supplement',
            signing: signing,
          ),
        ).called(1);
      });
    });
  });
}
