import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:checked_yaml/checked_yaml.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/build_trace_session.dart';
import 'package:shorebird_cli/src/artifact_builder/shorebird_tracer.dart';
import 'package:shorebird_cli/src/build_history.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/command_error.dart';
import 'package:shorebird_cli/src/commands/release/release.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/metadata/metadata.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_artifact_source.dart';
import 'package:shorebird_cli/src/release_build_check.dart';
import 'package:shorebird_cli/src/release_manifest.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_documentation.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/src/base/process.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

import '../../fakes.dart';
import '../../helpers.dart';
import '../../matchers.dart';
import '../../mocks.dart';

class _FakeReleaseManifest extends Fake implements ReleaseManifest {}

void main() {
  useTempWorkingDirectory();
  final caFixtures = packagePath(
    'test/src/selection_v3/fixtures/first-party-tls/ca-values',
  );
  final validCa = File('$caFixtures/valid-root.txt').readAsStringSync();
  final invalidCa = File('$caFixtures/self-issued-leaf.txt').readAsStringSync();
  group(ReleaseCommand, () {
    const appId = 'test-app-id';
    const appDisplayName = 'Test App';
    const flutterRevision = '83305b5088e6fe327fb3334a73ff190828d85713';
    const flutterVersionString = '3.22.0';
    final flutterVersion = Version(3, 22, 0);
    const releaseVersion = '1.2.3+1';
    const postReleaseInstructions = 'Make a patch!';
    const artifactDisplayName = 'Amiga app';
    const shorebirdYaml = ShorebirdYaml(
      appId: appId,
      baseUrl: 'https://updates.example.com',
      aotPatchAppBuildId: releaseVersion,
    );
    final toolchainId = 'sha256:${'a' * 64}';
    const releaseRoot = 'eyJjb250cmFjdF92ZXJzaW9uIjoyfQ==';
    final hardenedToolchain = ToolchainSecurity(
      profile: SecurityProfile.hardened,
      toolchainId: toolchainId,
      developmentExceptions: false,
      releaseRoot: releaseRoot,
    );
    const trustOnlyArguments = [
      '--no-version-check',
      'shorebird-verify-artifact',
      '--trust-only',
    ];
    final appMetadata = AppMetadata(
      appId: appId,
      displayName: appDisplayName,
      createdAt: DateTime(2023),
      updatedAt: DateTime(2023),
    );
    final release = Release(
      id: 0,
      appId: appId,
      version: releaseVersion,
      flutterRevision: flutterRevision,
      flutterVersion: flutterVersionString,
      displayName: '1.2.3+1',
      platforms: const {},
      selectionProtocol: 3,
      createdAt: DateTime(2023),
      updatedAt: DateTime(2023),
    );

    late ArgResults argResults;
    late ArtifactBuilder artifactBuilder;
    late Cache cache;
    late BuildHistory buildHistory;
    late CodePushClient codePushClient;
    late CodePushClientWrapper codePushClientWrapper;
    late Directory shorebirdRoot;
    late Directory projectRoot;
    late ShorebirdLogger logger;
    late Progress progress;
    late Releaser releaser;
    late ReleaseBuildCheck releaseBuildCheck;
    late File aab;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late ShorebirdProcess shorebirdProcess;
    late ShorebirdValidator shorebirdValidator;
    // Null reads the real toolchain security file under shorebirdRoot.
    late ToolchainSecurity? toolchainFloor;

    late ReleaseCommand command;

    Map<String, String>? platformEnvironment;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          artifactBuilderRef.overrideWith(() => artifactBuilder),
          buildTraceSessionRef.overrideWith(
            () => BuildTraceSession(commandStartedAt: DateTime(2023)),
          ),
          cacheRef.overrideWith(() => cache),
          buildHistoryRef.overrideWith(() => buildHistory),
          codePushClientWrapperRef.overrideWith(() => codePushClientWrapper),
          engineConfigRef,
          loggerRef.overrideWith(() => logger),
          processRef.overrideWith(() => shorebirdProcess),
          releaseBuildCheckRef.overrideWith(() => releaseBuildCheck),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          shorebirdTracerRef.overrideWith(ShorebirdTracer.new),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
          shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
          toolchainSecurityRef.overrideWith(
            () => toolchainFloor ?? ToolchainSecurity.load(shorebirdRoot),
          ),
          if (platformEnvironment case final environment?)
            platformRef.overrideWith(
              () => platformWithEnvironment(environment),
            ),
        },
      );
    }

    setUpAll(() {
      registerFallbackValue(FakeCreateBuildRunRequest());
      registerFallbackValue(Directory(''));
      registerFallbackValue(release);
      registerFallbackValue(ReleasePlatform.android);
      registerFallbackValue(ReleaseStatus.draft);
      registerFallbackValue(UpdateReleaseMetadata.forTest());
      registerFallbackValue(ReleaseType.android);
      registerFallbackValue(_FakeReleaseManifest());
      registerFallbackValue(<ReleaseArtifactSource>[]);
      registerFallbackValue(File(''));
      registerFallbackValue(SymbolsFormat.sbsymbols);
      registerFallbackValue(
        const ArtifactSigningRequest(mode: ReleaseSigningMode.unsigned),
      );
    });
    setUp(() {
      argResults = MockArgResults();
      artifactBuilder = MockArtifactBuilder();
      when(
        () => artifactBuilder.prepareBuildTrace(
          platform: any(named: 'platform'),
        ),
      ).thenAnswer((_) async {});
      when(artifactBuilder.writeBuildTraceSummary).thenReturn(null);
      cache = MockCache();
      buildHistory = BuildHistory(runId: 'run-id');
      codePushClient = MockCodePushClient();
      codePushClientWrapper = MockCodePushClientWrapper();
      when(
        () => codePushClientWrapper.codePushClient,
      ).thenReturn(codePushClient);
      when(
        () => codePushClient.createBuildRun(
          appId: any(named: 'appId'),
          request: any(named: 'request'),
        ),
      ).thenAnswer((_) async => const CreateBuildRunResponse(id: 1));
      when(
        () => codePushClient.updateBuildRun(
          appId: any(named: 'appId'),
          runId: any(named: 'runId'),
          releaseId: any(named: 'releaseId'),
        ),
      ).thenAnswer((_) async {});
      releaseBuildCheck = MockReleaseBuildCheck();
      when(
        () => releaseBuildCheck.probe(
          releaseType: any(named: 'releaseType'),
          path: any(named: 'path'),
          version: any(named: 'version'),
        ),
      ).thenAnswer(
        (_) async => const ReleaseBuildProbe(dartCode: {'arm64-v8a': 'code'}),
      );
      when(() => releaseBuildCheck.check(any())).thenAnswer((_) async {});
      when(
        () => releaseBuildCheck.checkBuilt(
          releaseType: any(named: 'releaseType'),
          path: any(named: 'path'),
          appId: any(named: 'appId'),
        ),
      ).thenAnswer((_) async {});
      logger = MockShorebirdLogger();
      progress = MockProgress();
      releaser = MockReleaser();
      when(() => releaser.minimumFlutterVersion).thenReturn(Version(0, 0, 0));
      when(
        () => releaser.addsToActiveRelease(any()),
      ).thenAnswer((_) async => false);
      shorebirdRoot = Directory.systemTemp.createTempSync();
      projectRoot = Directory.systemTemp.createTempSync();
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();
      shorebirdProcess = MockShorebirdProcess();
      shorebirdValidator = MockShorebirdValidator();
      toolchainFloor = hardenedToolchain;
      platformEnvironment = {
        buildManifestSigningKeyEnvironmentVariable:
            writeBuildManifestSigningKey(),
        releaseTrustEnvironmentVariable: writeReleaseTrust(),
        androidSigningCertEnvironmentVariable: 'a' * 64,
      };
      when(
        () => shorebirdProcess.run(
          'flutter',
          trustOnlyArguments,
          environment: any(named: 'environment'),
          runInShell: false,
        ),
      ).thenAnswer(
        (_) async =>
            const ShorebirdProcessResult(exitCode: 0, stdout: '', stderr: ''),
      );

      when(() => argResults['dry-run']).thenReturn(false);
      when(() => argResults['stage-only']).thenReturn(true);
      when(() => argResults.rest).thenReturn([]);
      when(() => argResults.arguments).thenReturn([]);
      when(() => argResults['platforms']).thenReturn(['android']);
      when(() => argResults['flutter-version']).thenReturn('latest');
      when(
        () => argResults[CommonArguments.patchSigningArg.name],
      ).thenReturn(true);
      when(() => argResults.wasParsed(any())).thenReturn(true);
      when(
        () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
      ).thenReturn(false);
      when(
        () => argResults.wasParsed(CommonArguments.publicKeyCmd.name),
      ).thenReturn(false);

      when(cache.updateAll).thenAnswer((_) async => {});

      when(
        () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
      ).thenAnswer((_) async => appMetadata);
      when(
        () => codePushClientWrapper.maybeGetRelease(
          appId: any(named: 'appId'),
          releaseVersion: any(named: 'releaseVersion'),
        ),
      ).thenAnswer((_) async => null);
      when(
        () => codePushClientWrapper.createRelease(
          appId: any(named: 'appId'),
          version: any(named: 'version'),
          flutterRevision: any(named: 'flutterRevision'),
          flutterVersion: any(named: 'flutterVersion'),
          platform: any(named: 'platform'),
          selectionProtocol: 3,
        ),
      ).thenAnswer((_) async => release);
      when(
        () => codePushClientWrapper.uploadReleaseArtifacts(
          appId: any(named: 'appId'),
          releaseId: any(named: 'releaseId'),
          sources: any(named: 'sources'),
          signing: any(named: 'signing'),
          message: any(named: 'message'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => codePushClientWrapper.createReleaseSymbols(
          appId: any(named: 'appId'),
          releaseId: any(named: 'releaseId'),
          platform: any(named: 'platform'),
          arch: any(named: 'arch'),
          format: any(named: 'format'),
          symbols: any(named: 'symbols'),
        ),
      ).thenAnswer((_) async {});
      when(
        () => codePushClientWrapper.updateReleaseStatus(
          appId: any(named: 'appId'),
          releaseId: any(named: 'releaseId'),
          platform: any(named: 'platform'),
          status: any(named: 'status'),
          metadata: any(named: 'metadata'),
          patchGroups: any(named: 'patchGroups'),
        ),
      ).thenAnswer((_) async {});

      when(() => logger.progress(any())).thenReturn(progress);

      when(() => releaser.artifactDisplayName).thenReturn(artifactDisplayName);
      when(() => releaser.assertPreconditions()).thenAnswer((_) async => {});
      when(() => releaser.assertArgsAreValid()).thenAnswer((_) async => {});
      when(() => releaser.buildReleaseArtifacts()).thenAnswer((_) async {
        writeReleaseRecord(command.releaseRecordDirectory!, toolchainId);
        return File('');
      });
      when(
        () => releaser.getReleaseVersion(
          releaseArtifactRoot: any(named: 'releaseArtifactRoot'),
        ),
      ).thenAnswer((_) async => releaseVersion);
      aab = File(
        p.join(projectRoot.path, 'build', 'app', 'app-release.aab'),
      )..createSync(recursive: true);
      when(() => releaser.projectRoot).thenReturn(projectRoot);
      when(() => releaser.manifestNameSuffix).thenReturn(null);
      when(() => releaser.signing).thenReturn(null);
      when(
        () => releaser.releaseArtifactSources(),
      ).thenAnswer(
        (_) async => [
          ReleaseArtifactSource(
            path: aab.path,
            name: 'aab',
            arch: 'aab',
            platform: ReleasePlatform.android,
            canSideload: true,
          ),
        ],
      );
      when(
        () => releaser.supplementArtifactSource(),
      ).thenReturn(null);
      when(() => releaser.symbolIndexes).thenReturn(const {});
      when(
        () => releaser.postReleaseInstructions,
      ).thenReturn(postReleaseInstructions);
      when(() => releaser.releaseType).thenReturn(ReleaseType.android);
      when(() => argResults['target-platform']).thenReturn(
        <String>['android-arm', 'android-arm64', 'android-x64'],
      );
      when(() => argResults['build-number']).thenReturn('1.0');
      when(
        () => artifactBuilder.verifyHardenedArtifact(
          artifactPath: any(named: 'artifactPath'),
          platform: any(named: 'platform'),
          recordManifests: any(named: 'recordManifests'),
          recordTargets: any(named: 'recordTargets'),
          stage: any(named: 'stage'),
          targetArches: any(named: 'targetArches'),
        ),
      ).thenAnswer((_) async => {'verified': true});
      when(() => releaser.useObfuscation).thenReturn(false);
      when(
        () => releaser.updatedReleaseMetadata(any()),
      ).thenAnswer((_) async => UpdateReleaseMetadata.forTest());

      when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(shorebirdYaml);
      when(
        () => shorebirdEnv.hostedUri,
      ).thenReturn(Uri.parse('https://updates.example.com'));
      when(
        () => shorebirdEnv.authServiceUri,
      ).thenReturn(Uri.parse('https://auth.example.com'));
      when(() => shorebirdEnv.getFlutterProjectRoot()).thenReturn(projectRoot);
      when(
        () => shorebirdEnv.artifactOrigins,
      ).thenReturn((mode: ArtifactOriginMode.split, mirrorUrl: null));
      when(() => shorebirdEnv.shorebirdRoot).thenReturn(shorebirdRoot);
      when(
        () => shorebirdEnv.getShorebirdProjectRoot(),
      ).thenReturn(projectRoot);
      when(() => shorebirdEnv.flutterRevision).thenReturn(flutterRevision);
      when(() => shorebirdEnv.usesShorebirdCodePushPackage).thenReturn(true);

      when(
        () => shorebirdFlutter.getVersionAndRevision(),
      ).thenAnswer((_) async => flutterRevision);
      when(
        () => shorebirdFlutter.getVersionForRevision(
          flutterRevision: any(named: 'flutterRevision'),
        ),
      ).thenAnswer((_) async => flutterVersionString);
      when(
        () => shorebirdFlutter.formatVersion(
          revision: any(named: 'revision'),
          version: any(named: 'version'),
        ),
      ).thenAnswer(
        (invocation) =>
            '${invocation.namedArguments[#version]} '
            '(${invocation.namedArguments[#revision]})',
      );
      when(
        () => shorebirdFlutter.installRevisionForBuild(
          revision: any(named: 'revision'),
          releaseType: any(named: 'releaseType'),
        ),
      ).thenAnswer((_) async => {});
      when(
        () => shorebirdFlutter.fetchRemoteRefs(),
      ).thenAnswer((_) async {});
      when(
        () => shorebirdFlutter.resolveFlutterVersion(any()),
      ).thenAnswer((_) async => flutterVersion);

      when(
        () => shorebirdValidator.validateFlavors(
          flavorArg: any(named: 'flavorArg'),
          releasePlatform: any(named: 'releasePlatform'),
        ),
      ).thenAnswer((_) async => {});

      command = ReleaseCommand(resolveReleaser: (_) => releaser)
        ..testArgResults = argResults
        ..testRunner = usageRunner();
    });

    test('has non-empty description', () {
      expect(command.description, isNotEmpty);
    });

    test('presents --no-upload as the advanced path, uploading by default', () {
      final option = command.argParser.options['upload']!;
      expect(option.defaultsTo, isTrue);
      expect(option.help, contains('Advanced'));
    });

    test('accepts a hidden --dd-max-bytes option with no default', () {
      final option = ReleaseCommand()
          .argParser
          .options[CommonArguments.ddMaxBytesArg.name]!;
      expect(option.hide, isTrue);
      expect(option.defaultsTo, isNull);
    });

    test('accepts a hidden --no-confirm and rejects --confirm', () {
      final parser = ReleaseCommand().argParser;
      expect(parser.options['no-confirm']!.hide, isTrue);
      expect(() => parser.parse(['--no-confirm']), returnsNormally);
      expect(
        () => parser.parse(['--confirm']),
        throwsA(isA<FormatException>()),
      );
    });

    group('getReleaser', () {
      test('maps the correct platform to the releaser', () async {
        expect(command.getReleaser(ReleaseType.aar), isA<AarReleaser>());
        expect(
          command.getReleaser(ReleaseType.android),
          isA<AndroidReleaser>(),
        );
        expect(command.getReleaser(ReleaseType.ios), isA<IosReleaser>());
        expect(
          command.getReleaser(ReleaseType.iosFramework),
          isA<IosFrameworkReleaser>(),
        );
        expect(command.getReleaser(ReleaseType.linux), isA<LinuxReleaser>());
        expect(command.getReleaser(ReleaseType.macos), isA<MacosReleaser>());
        expect(
          command.getReleaser(ReleaseType.windows),
          isA<WindowsReleaser>(),
        );
      });
    });

    group('when public key path is provided but no key exists', () {
      setUp(() {
        when(
          () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
        ).thenReturn(true);
        when(
          () => argResults[CommonArguments.publicKeyArg.name],
        ).thenReturn('/path/to/nonexistent/file');
      });

      test('throws a usage exception naming the flag', () async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '--public-key-path: no file found at /path/to/nonexistent/file.',
            ),
          ),
        );

        verifyNever(
          () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
        );
      });
    });

    group('--security-profile', () {
      const hardenedYaml = shorebirdYaml;

      void requestProfile(String profile) {
        when(
          () => argResults[ReleaseCommand.securityProfileOption],
        ).thenReturn(profile);
      }

      void expectNothingBuilt() {
        verifyNever(() => releaser.buildReleaseArtifacts());
        verifyNever(cache.updateAll);
        verifyNever(
          () => codePushClientWrapper.createRelease(
            appId: any(named: 'appId'),
            version: any(named: 'version'),
            flutterRevision: any(named: 'flutterRevision'),
            platform: any(named: 'platform'),
            selectionProtocol: 3,
          ),
        );
        verifyNever(
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            sources: any(named: 'sources'),
            signing: any(named: 'signing'),
          ),
        );
        verifyNever(
          () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
        );
        verifyNever(
          () => artifactBuilder.securityBuildEnvironment = any(),
        );
        verifyNever(() => releaser.requireManagedSigning = any());
      }

      Future<void> expectRefused(Pattern message) async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<PreconditionFailedExit>().having(
              (e) => e.failure.message,
              'message',
              contains(message),
            ),
          ),
        );
        expectNothingBuilt();
      }

      Future<void> expectUsageError(Pattern message) async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains(message),
            ),
          ),
        );
        expectNothingBuilt();
      }

      test('defaults to hardened and documents the profiles', () {
        final option = ReleaseCommand().argParser.options['security-profile']!;
        expect(option.defaultsTo, 'hardened');
        expect(option.valueHelp, 'hardened|hardened-diversified');
        expect(
          option.help,
          allOf(
            contains('hardened-diversified is hardened plus'),
            contains('SHOREBIRD_DIVERSIFICATION_PROFILE'),
          ),
        );
      });

      test('rejects an unknown profile', () async {
        requestProfile('strict');
        await expectUsageError(
          'must be hardened or hardened-diversified, not "strict"',
        );
      });

      group('on a legacy toolchain', () {
        setUp(() => toolchainFloor = ToolchainSecurity.legacyToolchain);

        test('refuses an explicit legacy release', () async {
          requestProfile('legacy');
          await expectUsageError(
            'legacy is unavailable for production releases',
          );
        });

        test('refuses the default profile', () async {
          await expectRefused('this toolchain was not built hardened');
        });

        test('refuses a hardened release', () async {
          requestProfile('hardened');
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(hardenedYaml);
          await expectRefused('this toolchain was not built hardened');
        });

        test('refuses a hardened-diversified release', () async {
          requestProfile('hardened-diversified');
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(hardenedYaml);
          await expectRefused(
            '--security-profile=hardened-diversified needs a '
            'hardened-diversified Shorebird toolchain, but this toolchain '
            'was not built hardened',
          );
        });
      });

      group('on a development toolchain', () {
        test('refuses a hardened release', () async {
          toolchainFloor = ToolchainSecurity(
            profile: SecurityProfile.hardened,
            toolchainId: toolchainId,
            developmentExceptions: true,
          );
          requestProfile('hardened');
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(hardenedYaml);
          await expectRefused('development security exceptions');
        });

        test(
          'refuses the default profile on a legacy development toolchain',
          () async {
            toolchainFloor = const ToolchainSecurity(
              profile: SecurityProfile.legacy,
              toolchainId: null,
              developmentExceptions: true,
            );
            await expectRefused('development security exceptions');
          },
        );
      });

      group('when the toolchain security file is invalid', () {
        test('fails closed before building', () async {
          ToolchainSecurity.fileIn(shorebirdRoot)
            ..createSync(recursive: true)
            ..writeAsStringSync('{"schema": 1');
          toolchainFloor = null;
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<PreconditionFailedExit>()),
          );
          verify(
            () => logger.err(any(that: contains('not valid JSON'))),
          ).called(1);
          verifyNever(() => releaser.buildReleaseArtifacts());
        });
      });

      group('on a hardened-diversified toolchain', () {
        const interpreterYaml = ShorebirdYaml(
          appId: appId,
          baseUrl: 'https://updates.example.com',
          aotPatchAppBuildId: releaseVersion,
          aotPatchRuntimeMode: 'dart-bytecode-interpreter',
          aotPatchBaseFlavorId: 'free',
          aotPatchBaseLicenseType: 'free',
          aotPatchKeyId: 'app-owned-provider-key',
        );
        late String profilePath;
        late String profileId;

        ToolchainSecurity diversifiedToolchain({
          required String id,
          bool development = false,
        }) => ToolchainSecurity(
          profile: SecurityProfile.hardenedDiversified,
          toolchainId: toolchainId,
          developmentExceptions: development,
          releaseRoot: releaseRoot,
          diversificationProfileId: id,
        );

        setUp(() {
          profilePath = writeDiversificationProfile();
          profileId = BytecodeProfile.load(profilePath).id;
          toolchainFloor = diversifiedToolchain(id: profileId);
          requestProfile('hardened-diversified');
          platformEnvironment = {
            buildManifestSigningKeyEnvironmentVariable:
                writeBuildManifestSigningKey(),
            releaseTrustEnvironmentVariable: writeReleaseTrust(),
            diversificationProfileEnvironmentVariable: profilePath,
          };
          when(
            () => shorebirdEnv.getFlutterProjectRoot(),
          ).thenReturn(projectRoot);
          when(() => argResults['codesign']).thenReturn(false);
          when(() => releaser.releaseType).thenReturn(ReleaseType.ios);
          // A contract v3 `flutter build` writes a release-record v3.
          when(() => releaser.buildReleaseArtifacts()).thenAnswer((_) async {
            writeReleaseRecord(
              command.releaseRecordDirectory!,
              toolchainId,
              diversificationProfileId: profileId,
            );
            return File('');
          });
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
          ).thenReturn(false);
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyCmd.name),
          ).thenReturn(false);
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(interpreterYaml);
          when(
            () => shorebirdEnv.artifactOrigins,
          ).thenReturn((mode: ArtifactOriginMode.split, mirrorUrl: null));
        });

        test('admits an iOS interpreter release, passes the diversified '
            'variables and the profile, and stores the v3 record', () async {
          await runWithOverrides(command.run);
          verify(() => releaser.publicationSelectionProtocol = 3).called(1);
          verify(
            () => artifactBuilder.securityBuildEnvironment = {
              'SHOREBIRD_SECURITY_PROFILE': 'hardened-diversified',
              'SHOREBIRD_TOOLCHAIN_ID': toolchainId,
              'SHOREBIRD_SECURITY_DEVELOPMENT_EXCEPTIONS': 'false',
              'SHOREBIRD_SELECTION_PROTOCOL': '3',
              'SHOREBIRD_RELEASE_ROOT': releaseRoot,
              'SHOREBIRD_RELEASE_MIN_DELEGATIONS_VERSION': '1',
              'SHOREBIRD_DIVERSIFICATION_PROFILE_ID': profileId,
              'SHOREBIRD_BUILD_MANIFEST_RECORD_DIR':
                  command.releaseRecordDirectory!.path,
            },
          ).called(1);
          final profile =
              verify(
                    () => artifactBuilder.bytecodeProfile = captureAny(),
                  ).captured.single
                  as BytecodeProfile;
          expect(profile.id, profileId);
          expect(profile.path, p.absolute(profilePath));
          verify(() => releaser.buildReleaseArtifacts()).called(1);
          final record = readReleaseRecord(
            command.releaseRecordDirectory!,
            diversificationProfileId: profileId,
          );
          expect(record['contract_version'], 3);
          expect(record['security_profile'], 'hardened-diversified');
          expect(record['diversification_profile_id'], profileId);
          verify(() => releaser.updatedReleaseMetadata(any())).called(1);
        });

        test('admits an iOS framework interpreter release', () {
          when(
            () => releaser.releaseType,
          ).thenReturn(ReleaseType.iosFramework);
          final profile = runWithOverrides(
            () => command.assertSecurityProfileAdmitted(releaser),
          );
          expect(profile?.id, profileId);
        });

        test('admits a macOS full replacement interpreter release', () {
          platformEnvironment = {
            ...platformEnvironment!,
            appleTeamIdsEnvironmentVariable: 'ABCDE12345',
          };
          when(() => releaser.releaseType).thenReturn(ReleaseType.macos);
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
            ShorebirdYaml.fromJson({
              ...interpreterYaml.toJson(),
              'aot_patch_full_replacement': true,
            }),
          );
          final profile = runWithOverrides(
            () => command.assertSecurityProfileAdmitted(releaser),
          );
          expect(profile?.id, profileId);
        });

        test('stops before activation when the build wrote a v2 '
            'record', () async {
          when(() => releaser.buildReleaseArtifacts()).thenAnswer((_) async {
            writeReleaseRecord(command.releaseRecordDirectory!, toolchainId);
            return File('');
          });
          await expectLater(
            runWithOverrides(command.run),
            throwsA(
              isA<PreconditionFailedExit>().having(
                (e) => e.failure.message,
                'message',
                contains('is not a contract v3 release record'),
              ),
            ),
          );
          verifyNever(
            () => codePushClientWrapper.uploadReleaseArtifacts(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              sources: any(named: 'sources'),
              signing: any(named: 'signing'),
            ),
          );
        });

        group('refuses a non-interpreter release', () {
          final cases = <String, void Function()>{
            'android': () => when(
              () => releaser.releaseType,
            ).thenReturn(ReleaseType.android),
            'linux': () => when(
              () => releaser.releaseType,
            ).thenReturn(ReleaseType.linux),
            'windows': () => when(
              () => releaser.releaseType,
            ).thenReturn(ReleaseType.windows),
            'iOS without aot_patch_runtime_mode': () => when(
              () => shorebirdEnv.getShorebirdYaml(),
            ).thenReturn(hardenedYaml),
            'iOS with aot_patch_runtime_mode: ios-aot-link': () =>
                when(
                  () => shorebirdEnv.getShorebirdYaml(),
                ).thenReturn(
                  ShorebirdYaml.fromJson({
                    ...interpreterYaml.toJson(),
                    'aot_patch_runtime_mode': 'ios-aot-link',
                  }),
                ),
            'macOS without full replacement': () => when(
              () => releaser.releaseType,
            ).thenReturn(ReleaseType.macos),
          };
          for (final MapEntry(key: name, value: configure) in cases.entries) {
            test(name, () async {
              configure();
              platformEnvironment = {
                ...platformEnvironment!,
                if (name == 'android')
                  androidSigningCertEnvironmentVariable: 'a' * 64,
                if (name == 'windows')
                  windowsSigningCertEnvironmentVariable: 'a' * 64,
                if (name.startsWith('macOS'))
                  appleTeamIdsEnvironmentVariable: 'ABCDE12345',
              };
              await expectRefused('needs a bytecode interpreter release');
            });
          }
        });

        test('refuses a conflicting iOS runtime selector', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            'SHOREBIRD_IOS_PATCH_RUNTIME_MODE': 'native-aot',
          };
          await expectUsageError('SHOREBIRD_IOS_PATCH_RUNTIME_MODE differs');
        });

        test('refuses a conflicting iOS native development opt-in', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            'SHOREBIRD_IOS_NATIVE_AOT_PATCH': '1',
          };
          await expectUsageError('Unset SHOREBIRD_IOS_NATIVE_AOT_PATCH');
        });

        test('refuses without SHOREBIRD_DIVERSIFICATION_PROFILE', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            diversificationProfileEnvironmentVariable: '',
          };
          await expectRefused('Set SHOREBIRD_DIVERSIFICATION_PROFILE');
        });

        test('refuses a file that is not a profile', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            diversificationProfileEnvironmentVariable: (File(
              p.join(Directory.systemTemp.createTempSync().path, 'p.json'),
            )..writeAsStringSync('{"schema": 1}')).path,
          };
          await expectRefused('is not a diversification profile');
        });

        test('refuses a profile the toolchain was not built with', () async {
          toolchainFloor = diversifiedToolchain(id: 'sha256:${'d' * 64}');
          await expectRefused(
            'but this toolchain was built with sha256:${'d' * 64}',
          );
        });

        test('refuses the DEVELOPMENT-ONLY profile on a production '
            'toolchain', () async {
          toolchainFloor = diversifiedToolchain(
            id: developmentDiversificationProfileId,
          );
          platformEnvironment = {
            ...platformEnvironment!,
            diversificationProfileEnvironmentVariable:
                developmentDiversificationProfilePath,
          };
          await expectRefused('DEVELOPMENT-ONLY');
        });

        test('refuses a development toolchain', () async {
          toolchainFloor = diversifiedToolchain(
            id: developmentDiversificationProfileId,
            development: true,
          );
          platformEnvironment = {
            ...platformEnvironment!,
            diversificationProfileEnvironmentVariable:
                developmentDiversificationProfilePath,
          };
          await expectRefused('development security exceptions');
        });

        test('still applies every hardened refusal', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            releaseTrustEnvironmentVariable: '',
          };
          await expectRefused('cannot sign its build manifest');
          platformEnvironment = {
            ...platformEnvironment!,
            releaseTrustEnvironmentVariable: writeReleaseTrust(),
          };
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
            ShorebirdYaml.fromJson({
              ...interpreterYaml.toJson(),
              'base_url': 'http://updates.example.com',
            }),
          );
          await expectRefused('must use https');
        });

        test('refuses a hardened release', () async {
          requestProfile('hardened');
          await expectRefused(
            'This Shorebird toolchain is hardened-diversified ($toolchainId), '
            'so it cannot build a hardened release.',
          );
        });

        test('refuses a legacy release', () async {
          requestProfile('legacy');
          await expectUsageError(
            'legacy is unavailable for production releases',
          );
        });
      });

      group('on a hardened toolchain', () {
        setUp(() {
          toolchainFloor = hardenedToolchain;
          platformEnvironment = {
            buildManifestSigningKeyEnvironmentVariable:
                writeBuildManifestSigningKey(),
            releaseTrustEnvironmentVariable: writeReleaseTrust(),
            androidSigningCertEnvironmentVariable: 'a' * 64,
          };
          when(
            () => shorebirdEnv.getFlutterProjectRoot(),
          ).thenReturn(projectRoot);
          // `flutter build` writes the release record; the mock build does
          // what a contract v2 Flutter does.
          when(() => releaser.buildReleaseArtifacts()).thenAnswer((_) async {
            writeReleaseRecord(command.releaseRecordDirectory!, toolchainId);
            return File('');
          });
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
          ).thenReturn(false);
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyCmd.name),
          ).thenReturn(false);
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(hardenedYaml);
          when(
            () => shorebirdEnv.artifactOrigins,
          ).thenReturn((mode: ArtifactOriginMode.split, mirrorUrl: null));
        });

        test('refuses the legacy all-in-one artifact mirror', () async {
          when(() => shorebirdEnv.artifactOrigins).thenReturn((
            mode: ArtifactOriginMode.legacyMirror,
            mirrorUrl: 'http://localhost:8080/download.flutter.io',
          ));
          await expectUsageError(
            'resolve only through the signed artifact catalog',
          );
        });

        test('refuses inherited development exceptions', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            securityDevelopmentExceptionsEnvironmentVariable: 'true',
          };
          await expectRefused(securityDevelopmentExceptionsEnvironmentVariable);
          verifyZeroInteractions(shorebirdProcess);
        });

        test('refuses a forwarded local engine override', () async {
          when(() => argResults.rest).thenReturn(['--local-engine=debug']);
          await expectUsageError('Production releases use the pinned engine');
          verifyZeroInteractions(shorebirdProcess);
        });

        test('refuses an inherited prebuilt engine override', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            'FLUTTER_PREBUILT_ENGINE_VERSION': 'another-revision',
          };
          await expectUsageError('Production releases use the pinned engine');
          verifyZeroInteractions(shorebirdProcess);
        });

        test('refuses an inherited compiled runtime override', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            'SHOREBIRD_AOT_PATCH_RUNTIME_MODE': 'dart-bytecode-interpreter',
          };
          await expectUsageError('Unset SHOREBIRD_AOT_PATCH_RUNTIME_MODE');
          verifyZeroInteractions(shorebirdProcess);
        });

        test(
          'refuses a plaintext publication URL with an HTTPS app base URL',
          () async {
            when(
              () => shorebirdEnv.hostedUri,
            ).thenReturn(Uri.parse('http://localhost:8080'));
            await expectRefused('The publication API needs an HTTPS URL');
            verifyZeroInteractions(shorebirdProcess);
            verifyNever(releaser.assertPreconditions);
          },
        );

        test(
          'refuses a plaintext auth service before invoking Flutter',
          () async {
            when(
              () => shorebirdEnv.authServiceUri,
            ).thenReturn(Uri.parse('http://localhost:8080/auth'));
            await expectRefused(
              'The publication authentication service needs an HTTPS URL',
            );
            verifyZeroInteractions(shorebirdProcess);
            verifyNever(releaser.assertPreconditions);
          },
        );

        test('refuses a publication base URL with a query', () async {
          when(() => shorebirdEnv.hostedUri).thenReturn(
            Uri.parse('https://updates.example.com?path=other'),
          );
          await expectRefused(
            'Remove user info, query parameters and fragments',
          );
          verifyZeroInteractions(shorebirdProcess);
        });

        test(
          'refuses invalid trust before preparing or building any target',
          () async {
            when(
              () => argResults['platforms'],
            ).thenReturn(['android', 'linux']);
            when(
              () => shorebirdProcess.run(
                'flutter',
                trustOnlyArguments,
                environment: any(named: 'environment'),
                runInShell: false,
              ),
            ).thenAnswer(
              (_) async => const ShorebirdProcessResult(
                exitCode: 1,
                stdout: '',
                stderr: 'trust_unverified: delegations signature',
              ),
            );
            await expectRefused('trust_unverified: delegations signature');
            verifyNever(
              () => shorebirdFlutter.installRevision(
                revision: any(named: 'revision'),
              ),
            );
          },
        );

        test(
          'validates the second target before verifying trust or building',
          () async {
            final secondReleaser = MockReleaser();
            when(
              () => argResults['platforms'],
            ).thenReturn(['android', 'windows']);
            when(
              () => secondReleaser.releaseType,
            ).thenReturn(ReleaseType.windows);
            when(secondReleaser.assertPreconditions).thenAnswer((_) async {});
            when(
              () => secondReleaser.minimumFlutterVersion,
            ).thenReturn(Version(0, 0, 0));
            when(() => secondReleaser.useObfuscation).thenReturn(false);
            when(secondReleaser.assertArgsAreValid).thenAnswer((_) async {});
            command = ReleaseCommand(
              resolveReleaser: (type) =>
                  type == ReleaseType.windows ? secondReleaser : releaser,
            )..testArgResults = argResults;
            platformEnvironment = {
              ...platformEnvironment!,
              androidSigningCertEnvironmentVariable: 'a' * 64,
            };

            await expectRefused(windowsSigningCertEnvironmentVariable);
            verify(releaser.assertArgsAreValid).called(1);
            verifyZeroInteractions(shorebirdProcess);
            verifyNever(secondReleaser.buildReleaseArtifacts);
          },
        );

        test('refuses a legacy release', () async {
          requestProfile('legacy');
          await expectUsageError(
            'legacy is unavailable for production releases',
          );
        });

        test(
          'refuses an incompatible second target before full replacement',
          () async {
            final android = MockReleaser();
            when(() => argResults['platforms']).thenReturn(['ios', 'android']);
            when(() => releaser.releaseType).thenReturn(ReleaseType.ios);
            when(() => android.releaseType).thenReturn(ReleaseType.android);
            when(android.assertPreconditions).thenAnswer((_) async {});
            when(
              () => android.minimumFlutterVersion,
            ).thenReturn(Version(0, 0, 0));
            when(() => android.useObfuscation).thenReturn(false);
            when(android.assertArgsAreValid).thenAnswer((_) async {});
            when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'https://updates.example.com',
                aotPatchAppBuildId: releaseVersion,
                aotPatchRuntimeMode: 'dart-bytecode-interpreter',
                aotPatchFullReplacement: true,
                aotPatchBaseFlavorId: 'free',
                aotPatchBaseLicenseType: 'free',
                aotPatchKeyId: 'app-key',
              ),
            );
            command =
                ReleaseCommand(
                    resolveReleaser: (type) =>
                        type == ReleaseType.android ? android : releaser,
                  )
                  ..testArgResults = argResults
                  ..testRunner = usageRunner();

            await expectUsageError(
              'Protocol 3 requires a supported native, Apple interpreter '
              'or iOS AOT link host',
            );
            verify(releaser.assertArgsAreValid).called(1);
            verifyZeroInteractions(shorebirdProcess);
            verifyNever(android.buildReleaseArtifacts);
          },
        );

        test(
          'admits the linked iOS app through the stock trust check',
          () async {
            platformEnvironment!.remove(androidSigningCertEnvironmentVariable);
            when(() => argResults['platforms']).thenReturn(['ios']);
            when(() => argResults['codesign']).thenReturn(true);
            when(() => releaser.releaseType).thenReturn(ReleaseType.ios);
            when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'https://updates.example.com',
                selectionProtocol: 3,
                aotPatchAppBuildId: releaseVersion,
                aotPatchRuntimeMode: 'ios-aot-link',
              ),
            );
            when(
              () => shorebirdProcess.run(
                'flutter',
                trustOnlyArguments,
                environment: any(named: 'environment'),
                runInShell: false,
              ),
            ).thenAnswer(
              (_) async => const ShorebirdProcessResult(
                exitCode: 1,
                stdout: '',
                stderr: 'linked application reached trust verification',
              ),
            );
            await expectRefused(
              'linked application reached trust verification',
            );
            verifyNever(releaser.buildReleaseArtifacts);
          },
        );

        test(
          'scopes Android signing pins while preparing Android and Linux',
          () async {
            final ios = MockReleaser();
            when(
              () => argResults['platforms'],
            ).thenReturn(['android', 'linux']);
            when(() => argResults['codesign']).thenReturn(false);
            when(() => ios.releaseType).thenReturn(ReleaseType.linux);
            when(ios.assertPreconditions).thenAnswer((_) async {});
            when(ios.assertArgsAreValid).thenAnswer((_) async {});
            when(() => ios.useObfuscation).thenReturn(false);
            when(() => ios.minimumFlutterVersion).thenReturn(Version(0, 0, 0));
            when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'https://updates.example.com',
                aotPatchAppBuildId: releaseVersion,
                aotPatchRuntimeMode: 'native-aot',
              ),
            );
            // Both targets must pass admission before this trust check.
            when(
              () => shorebirdProcess.run(
                'flutter',
                trustOnlyArguments,
                environment: any(named: 'environment'),
                runInShell: false,
              ),
            ).thenAnswer(
              (_) async => const ShorebirdProcessResult(
                exitCode: 1,
                stdout: '',
                stderr: 'test reached trust verification',
              ),
            );
            command = ReleaseCommand(
              resolveReleaser: (type) =>
                  type == ReleaseType.linux ? ios : releaser,
            )..testArgResults = argResults;
            await expectRefused('test reached trust verification');
            verify(ios.assertArgsAreValid).called(1);
          },
        );

        test('stages a hardened protocol 3 release and an HTTPS '
            'base_url and passes exactly the hardened variables', () async {
          // A stale record of an earlier build is never attributed.
          final stale = Directory(
            p.join(projectRoot.path, 'build', 'shorebird', 'release-record'),
          )..createSync(recursive: true);
          File(p.join(stale.path, 'stale.json')).writeAsStringSync('{}');
          platformEnvironment = {
            ...platformEnvironment!,
            securityProfileEnvironmentVariable: 'legacy',
            toolchainIdEnvironmentVariable: 'wrong toolchain',
            releaseRootEnvironmentVariable: 'wrong root',
            releaseMinDelegationsVersionEnvironmentVariable: '0',
            diversificationProfileIdEnvironmentVariable: 'wrong profile',
          };
          await runWithOverrides(command.run);
          verifyInOrder([
            () => shorebirdProcess.run(
              'flutter',
              trustOnlyArguments,
              environment: {
                ...hardenedToolchain.buildEnvironment,
                securityDevelopmentExceptionsEnvironmentVariable: 'false',
                'SHOREBIRD_SELECTION_PROTOCOL': '3',
                diversificationProfileIdEnvironmentVariable: '',
              },
              runInShell: false,
            ),
            cache.updateAll,
            releaser.buildReleaseArtifacts,
          ]);
          verify(() => releaser.publicationSelectionProtocol = 3).called(1);
          verify(
            () => artifactBuilder.securityBuildEnvironment = {
              'SHOREBIRD_SECURITY_PROFILE': 'hardened',
              'SHOREBIRD_DIVERSIFICATION_PROFILE_ID': '',
              'SHOREBIRD_TOOLCHAIN_ID': toolchainId,
              'SHOREBIRD_SECURITY_DEVELOPMENT_EXCEPTIONS': 'false',
              'SHOREBIRD_SELECTION_PROTOCOL': '3',
              'SHOREBIRD_RELEASE_ROOT': releaseRoot,
              'SHOREBIRD_RELEASE_MIN_DELEGATIONS_VERSION': '1',
              androidSigningCertEnvironmentVariable: 'a' * 64,
              'SHOREBIRD_BUILD_MANIFEST_RECORD_DIR': stale.path,
            },
          ).called(1);
          // Hardened builds stay canonical: no diversification profile.
          verifyNever(() => artifactBuilder.bytecodeProfile = any());
          final record = readReleaseRecord(command.releaseRecordDirectory!);
          expect(record['schema'], 'open-shorebird.release-record');
          expect(record['toolchain_id'], toolchainId);
          expect(record['build_manifests'], hasLength(1));
          verify(() => releaser.updatedReleaseMetadata(any())).called(1);
        });

        test('re-verifies the distributable against the release record before '
            'uploading', () async {
          await runWithOverrides(command.run);
          verify(
            () => artifactBuilder.verifyHardenedArtifact(
              artifactPath: any(named: 'artifactPath'),
              platform: 'android',
              recordManifests: ['a' * 64],
              targetArches: ['aarch64', 'arm', 'x86_64'],
            ),
          ).called(1);
        });

        test('verifies the uploaded and published AAR as components', () async {
          when(() => releaser.releaseType).thenReturn(ReleaseType.aar);
          when(
            () => shorebirdEnv.androidPackageName,
          ).thenReturn('com.example.flutter');
          when(
            () => shorebirdEnv.getShorebirdProjectRoot(),
          ).thenReturn(projectRoot);
          await runWithOverrides(command.run);
          verify(
            () => artifactBuilder.verifyHardenedArtifact(
              artifactPath: any(
                named: 'artifactPath',
                that: endsWith('flutter_release-1.0.aar'),
              ),
              platform: 'android',
              recordManifests: ['a' * 64],
              stage: 'component',
              targetArches: ['aarch64', 'arm', 'x86_64'],
            ),
          ).called(2);
        });

        test('a distributable that fails re-verification is never '
            'uploaded', () async {
          when(
            () => artifactBuilder.verifyHardenedArtifact(
              artifactPath: any(named: 'artifactPath'),
              platform: any(named: 'platform'),
              recordManifests: any(named: 'recordManifests'),
              recordTargets: any(named: 'recordTargets'),
              stage: any(named: 'stage'),
              targetArches: any(named: 'targetArches'),
            ),
          ).thenThrow(
            ArtifactBuildException(
              'module_mismatch: the packaged android/aarch64 engine module',
            ),
          );
          await expectLater(
            runWithOverrides(command.run),
            exitsWithError(
              message: contains('module_mismatch'),
              exitCode: ExitCode.software,
            ),
          );
          verifyNever(
            () => codePushClientWrapper.uploadReleaseArtifacts(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              sources: any(named: 'sources'),
              signing: any(named: 'signing'),
            ),
          );
        });

        test('stops before activation when the build wrote no release '
            'record', () async {
          when(
            () => releaser.buildReleaseArtifacts(),
          ).thenAnswer((_) async => File(''));
          await expectLater(
            runWithOverrides(command.run),
            throwsA(
              isA<PreconditionFailedExit>().having(
                (e) => e.failure.message,
                'message',
                contains('wrote no release record'),
              ),
            ),
          );
          // Built, but nothing uploaded and the release never activated.
          verifyNever(
            () => codePushClientWrapper.uploadReleaseArtifacts(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              sources: any(named: 'sources'),
              signing: any(named: 'signing'),
            ),
          );
        });

        test(
          'refuses before upload when the record has no manifest bindings',
          () async {
            when(() => releaser.buildReleaseArtifacts()).thenAnswer((_) async {
              final directory = command.releaseRecordDirectory!;
              writeReleaseRecord(directory, toolchainId);
              final file = directory.listSync().whereType<File>().single;
              final record =
                  jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
              file.writeAsStringSync(
                jsonEncode({...record, 'build_manifests': <Object?>[]}),
              );
              return File('');
            });
            await expectLater(
              runWithOverrides(command.run),
              throwsA(
                isA<PreconditionFailedExit>().having(
                  (e) => e.failure.message,
                  'message',
                  contains('has no build manifest bindings'),
                ),
              ),
            );
            verifyNever(
              () => codePushClientWrapper.uploadReleaseArtifacts(
                appId: any(named: 'appId'),
                releaseId: any(named: 'releaseId'),
                sources: any(named: 'sources'),
                signing: any(named: 'signing'),
              ),
            );
          },
        );

        test('refuses a release without a release-trust bundle', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            releaseTrustEnvironmentVariable: '',
          };
          await expectRefused('cannot sign its build manifest');
          verifyNever(() => releaser.buildReleaseArtifacts());
        });

        test('refuses a hardened-diversified release', () async {
          requestProfile('hardened-diversified');
          await expectRefused(
            'This Shorebird toolchain is hardened ($toolchainId), so it '
            'cannot build a hardened-diversified release.',
          );
        });

        test('refuses a release that cannot sign its build manifest', () async {
          for (final environment in <Map<String, String>>[
            {buildManifestSigningKeyEnvironmentVariable: ''},
            {buildManifestSigningKeyEnvironmentVariable: '/no/such/key.pem'},
            {
              buildManifestSigningKeyEnvironmentVariable: (File(
                p.join(Directory.systemTemp.createTempSync().path, 'k'),
              )..writeAsStringSync('not a key')).path,
            },
            {
              ...platformEnvironment!,
              appleTeamIdsEnvironmentVariable: 'ABCDE12345',
            },
          ]) {
            platformEnvironment = {
              buildManifestSigningKeyEnvironmentVariable: '',
              androidSigningCertEnvironmentVariable: '',
              appleTeamIdsEnvironmentVariable: '',
              ...environment,
            };
            await expectRefused('cannot sign its build manifest');
          }
          verifyNever(() => releaser.buildReleaseArtifacts());
        });

        test('admits a declared Android signer certificate', () async {
          platformEnvironment = {
            ...platformEnvironment!,
            androidSigningCertEnvironmentVariable: 'AB:${'CD:' * 30}EF',
          };
          await runWithOverrides(command.run);
          verify(() => releaser.buildReleaseArtifacts()).called(1);
        });

        Future<int> runWithSourceCa(
          String certificate, {
          String extra = '',
        }) {
          File(p.join(projectRoot.path, 'shorebird.yaml')).writeAsStringSync(
            '''
app_id: $appId
selection_protocol: 3
base_url: https://127.0.0.1:8443/team/
aot_patch_app_build_id: $releaseVersion
update_service_ca_der: $certificate
$extra
''',
          );
          const sourceEnv = ShorebirdEnv();
          when(shorebirdEnv.getShorebirdYaml).thenAnswer(
            (_) => sourceEnv.getShorebirdYaml(),
          );
          return IOOverrides.runZoned(
            () => runWithOverrides(command.run),
            getCurrentDirectory: () => projectRoot,
          );
        }

        test(
          'checks an explicit protocol 3 CA from the real source reader',
          () async {
            expect(await runWithSourceCa(validCa), ExitCode.success.code);
            verify(
              () => shorebirdProcess.run(
                'flutter',
                trustOnlyArguments,
                environment: any(named: 'environment'),
                runInShell: false,
              ),
            ).called(1);
            verify(() => releaser.buildReleaseArtifacts()).called(1);
          },
        );

        test(
          'rejects a non-CA certificate before authentication or build',
          () async {
            await expectLater(
              runWithSourceCa(invalidCa),
              throwsA(isA<SelectionV3Exception>()),
            );
            verifyZeroInteractions(shorebirdProcess);
            verifyZeroInteractions(codePushClientWrapper);
            verifyNever(() => releaser.buildReleaseArtifacts());
          },
        );

        test(
          'rejects unknown source fields before authentication or build',
          () async {
            await expectLater(
              runWithSourceCa(validCa, extra: 'unrelated_field: true'),
              throwsA(isA<ParsedYamlException>()),
            );
            verifyZeroInteractions(shorebirdProcess);
            verifyZeroInteractions(codePushClientWrapper);
            verifyNever(() => releaser.buildReleaseArtifacts());
          },
        );

        for (final protocol in [1, 2]) {
          test(
            'rejects explicit protocol $protocol before build or upload',
            () async {
              when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
                ShorebirdYaml(
                  appId: appId,
                  baseUrl: 'https://updates.example.com',
                  selectionProtocol: protocol,
                  aotPatchAppBuildId: releaseVersion,
                ),
              );
              await expectUsageError(
                'New hardened releases require selection_protocol: 3',
              );
              verifyZeroInteractions(shorebirdProcess);
            },
          );
        }

        test('requires an exact build ID before trust or build', () async {
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
            const ShorebirdYaml(
              appId: appId,
              baseUrl: 'https://updates.example.com',
            ),
          );
          await expectUsageError('Protocol 3 requires aot_patch_app_build_id');
          verifyZeroInteractions(shorebirdProcess);
        });

        group('flutter_version in shorebird.yaml', () {
          void pin(String value) {
            File(p.join(projectRoot.path, 'shorebird.yaml')).writeAsStringSync(
              'app_id: $appId\nflutter_version: $value\n',
            );
          }

          setUp(() {
            when(
              () => argResults.wasParsed('flutter-version'),
            ).thenReturn(false);
            when(
              () => shorebirdEnv.installedFlutterVersion,
            ).thenReturn(flutterVersionString);
          });

          for (final value in [flutterRevision, flutterVersionString, '3.22']) {
            test('accepts the installed Flutter matching $value', () async {
              pin(value);
              await runWithOverrides(command.run);
              verify(() => releaser.buildReleaseArtifacts()).called(1);
              verifyNever(shorebirdFlutter.fetchRemoteRefs);
            });
          }

          test(
            'accepts an installed build of the requested LTS line',
            () async {
              pin('3.44-lts');
              when(
                () => shorebirdEnv.installedFlutterVersion,
              ).thenReturn('3.44.9-lts.2');
              await runWithOverrides(command.run);
              verify(() => releaser.buildReleaseArtifacts()).called(1);
              verifyNever(shorebirdFlutter.fetchRemoteRefs);
            },
          );

          for (final (line, installed) in [
            ('3.44', '3.44.9-lts.2'),
            ('3.44-lts', '3.44.9'),
          ]) {
            test('rejects $line with installed Flutter $installed', () async {
              pin(line);
              when(
                () => shorebirdEnv.installedFlutterVersion,
              ).thenReturn(installed);
              await expectUsageError('does not match the installed toolchain');
              verifyNever(releaser.buildReleaseArtifacts);
              verifyNever(shorebirdFlutter.fetchRemoteRefs);
            });
          }

          for (final value in ['3.23', '3.22.1', 'abcdef123456']) {
            test(
              'rejects a different Flutter $value before building',
              () async {
                pin(value);
                await expectUsageError(
                  'does not match the installed toolchain',
                );
                verifyNever(shorebirdFlutter.fetchRemoteRefs);
              },
            );
          }

          test('rejects an invalid version', () async {
            pin('stable');
            await expectUsageError('not a Flutter version');
          });

          test('rejects a multiline value', () async {
            pin('\n  3.22');
            await expectUsageError("Couldn't read flutter_version");
          });

          test('an explicit latest flag takes precedence', () async {
            pin('3.23');
            when(
              () => argResults.wasParsed('flutter-version'),
            ).thenReturn(true);
            await runWithOverrides(command.run);
            verify(() => releaser.buildReleaseArtifacts()).called(1);
            verifyNever(shorebirdFlutter.fetchRemoteRefs);
          });
        });

        test('admits --flutter-version naming the pinned revision', () async {
          when(() => argResults['flutter-version']).thenReturn(flutterRevision);
          await runWithOverrides(command.run);
          verify(
            () => shorebirdFlutter.installRevisionForBuild(
              revision: flutterRevision,
              releaseType: ReleaseType.android,
            ),
          ).called(1);
          verify(() => releaser.buildReleaseArtifacts()).called(1);
        });

        for (final override in ['3.22.0', 'system', 'fvm']) {
          test('refuses --flutter-version=$override', () async {
            when(() => argResults['flutter-version']).thenReturn(override);
            await expectUsageError(
              "builds with the installed toolchain's own Flutter "
              '($flutterRevision)',
            );
            verifyNever(shorebirdFlutter.getSystemVersion);
            verifyNever(shorebirdFlutter.getFvmVersion);
            verifyNever(shorebirdFlutter.fetchRemoteRefs);
          });
        }

        test('refuses --public-key-path', () async {
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
          ).thenReturn(true);
          await expectUsageError(
            'independently delegated artifact signing',
          );
        });

        test('refuses --public-key-cmd', () async {
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyCmd.name),
          ).thenReturn(true);
          await expectUsageError(
            'independently delegated artifact signing',
          );
        });

        test('refuses --no-patch-signing', () async {
          when(
            () => argResults[CommonArguments.patchSigningArg.name],
          ).thenReturn(false);
          await expectUsageError('Remove the legacy patch signing flags');
        });

        test('refuses a checked-in security key', () async {
          File(p.join(projectRoot.path, 'shorebird.yaml')).writeAsStringSync(
            'app_id: $appId\nsecurity_profile: hardened\n',
          );
          await expectRefused('must not set security_profile');
        });

        group('refuses shorebird.yaml', () {
          final cases = <String, (ShorebirdYaml, String)>{
            'without base_url': (
              const ShorebirdYaml(appId: appId),
              'must set base_url',
            ),
            'with an http base_url': (
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'http://updates.example.com',
              ),
              'must use https',
            ),
            'with an http loopback base_url': (
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'http://127.0.0.1:8080',
              ),
              'must use https',
            ),
            'with an http localhost base_url': (
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'http://localhost:8080',
              ),
              'must use https',
            ),
            'with user info in base_url': (
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'https://user:secret@updates.example.com',
              ),
              'must not contain user info',
            ),
            'with a base_url without a host': (
              const ShorebirdYaml(appId: appId, baseUrl: 'https:///updates'),
              'must name a host',
            ),
            'with patch_verification: install_only': (
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'https://updates.example.com',
                patchVerification: PatchVerification.installOnly,
              ),
              'patch_verification in shorebird.yaml must be strict',
            ),
            'with patch_response_verification: optional': (
              const ShorebirdYaml(
                appId: appId,
                baseUrl: 'https://updates.example.com',
                patchResponseVerification: PatchResponseVerification.optional,
              ),
              'patch_response_verification in shorebird.yaml must be required',
            ),
          };
          for (final MapEntry(key: name, value: (yaml, message))
              in cases.entries) {
            test(name, () async {
              when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(yaml);
              await expectRefused(message);
            });
          }
        });

        test('admits explicit strict and required verification', () async {
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
            const ShorebirdYaml(
              appId: appId,
              baseUrl: 'https://updates.example.com/api',
              aotPatchAppBuildId: releaseVersion,
              patchVerification: PatchVerification.strict,
              patchResponseVerification: PatchResponseVerification.required,
            ),
          );
          await runWithOverrides(command.run);
          verify(() => releaser.buildReleaseArtifacts()).called(1);
        });
      });
    });

    group('when --build-name is provided and existing release exists', () {
      final existingRelease = Release(
        id: 0,
        appId: appId,
        version: releaseVersion,
        flutterRevision: flutterRevision,
        flutterVersion: flutterVersionString,
        displayName: '1.2.3+1',
        platforms: const {
          ReleasePlatform.android: ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        },
        selectionProtocol: 3,
        createdAt: DateTime(2023),
        updatedAt: DateTime(2023),
      );
      setUp(() {
        when(
          () => argResults[CommonArguments.buildNameArg.name],
        ).thenReturn('1.2.3');
        when(
          () => argResults[CommonArguments.buildNumberArg.name],
        ).thenReturn('1');

        when(
          () => codePushClientWrapper.maybeGetRelease(
            appId: appId,
            releaseVersion: releaseVersion,
          ),
        ).thenAnswer((_) async => existingRelease);

        when(
          () => codePushClientWrapper.ensureReleaseIsNotActive(
            release: existingRelease,
            platform: ReleasePlatform.android,
          ),
        ).thenThrow(ProcessExit(ExitCode.software.code));
      });

      test('fails fast instead of building', () async {
        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );
        verify(
          () => codePushClientWrapper.ensureReleaseIsNotActive(
            release: existingRelease,
            platform: ReleasePlatform.android,
          ),
        ).called(1);
        verifyNever(() => releaser.buildReleaseArtifacts());
      });

      test('protocol 3 keeps the active architecture set immutable', () async {
        when(
          () => releaser.addsToActiveRelease(any()),
        ).thenAnswer((_) async => true);
        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );
        verifyNever(releaser.buildReleaseArtifacts);
      });
    });

    test('executes commands in order, completes successfully', () async {
      final exitCode = await runWithOverrides(command.run);
      expect(exitCode, equals(ExitCode.success.code));

      verifyInOrder([
        () => releaser.publicationSelectionProtocol = 3,
        releaser.assertPreconditions,
        releaser.assertArgsAreValid,
        () => shorebirdValidator.validateFlavors(
          flavorArg: null,
          releasePlatform: ReleasePlatform.android,
        ),
        () => codePushClientWrapper.getApp(appId: appId),
        () => releaser.crashReportingEnabled = false,
        () => logger.info(
          'Building $artifactDisplayName with Flutter $flutterRevision',
        ),
        () => releaser.buildReleaseArtifacts(),
        () => releaser.getReleaseVersion(
          releaseArtifactRoot: any(named: 'releaseArtifactRoot'),
        ),
        () => releaser.releaseArtifactSources(),
        () => releaseBuildCheck.checkBuilt(
          releaseType: ReleaseType.android,
          path: aab.path,
          appId: appId,
        ),
        () => codePushClientWrapper.createRelease(
          appId: appId,
          version: releaseVersion,
          flutterRevision: flutterRevision,
          flutterVersion: flutterVersionString,
          platform: ReleasePlatform.android,
          selectionProtocol: 3,
        ),
        () => codePushClientWrapper.uploadReleaseArtifacts(
          appId: appId,
          releaseId: release.id,
          sources: [
            ReleaseArtifactSource(
              path: aab.path,
              name: 'aab',
              arch: 'aab',
              platform: ReleasePlatform.android,
              canSideload: true,
            ),
          ],
          signing: null,
        ),
        () => logger.success('''

✅ Staged Release ${release.version}!'''),
        () => logger.info(postReleaseInstructions),
        // Recorded once, at the end, with the release it made.
        () => codePushClient.createBuildRun(
          appId: appId,
          request: any(
            named: 'request',
            that: isA<CreateBuildRunRequest>()
                .having((r) => r.releaseId, 'releaseId', release.id)
                .having((r) => r.outcome, 'outcome', BuildRunOutcome.succeeded),
          ),
        ),
      ]);
      // Plain release neither hashes the build nor links a run.
      verifyNever(
        () => releaseBuildCheck.probe(
          releaseType: any(named: 'releaseType'),
          path: any(named: 'path'),
          version: any(named: 'version'),
        ),
      );
      verifyNever(() => releaseBuildCheck.check(any()));
      verifyNever(
        () => codePushClient.updateBuildRun(
          appId: any(named: 'appId'),
          runId: any(named: 'runId'),
          releaseId: any(named: 'releaseId'),
        ),
      );
      verifyNever(
        () => codePushClientWrapper.createReleaseSymbols(
          appId: any(named: 'appId'),
          releaseId: any(named: 'releaseId'),
          platform: any(named: 'platform'),
          arch: any(named: 'arch'),
          format: any(named: 'format'),
          symbols: any(named: 'symbols'),
        ),
      );

      expect(
        File(
          p.join(
            projectRoot.path,
            'build',
            'shorebird',
            'release-android.json',
          ),
        ).existsSync(),
        isFalse,
      );
    });

    test(
      'requires patch groups at finalization for a staged release',
      () async {
        when(() => argResults['patch-group']).thenReturn(['stable']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (error) => error.message,
              'message',
              contains('shorebird release-finalize'),
            ),
          ),
        );
        verifyNever(releaser.buildReleaseArtifacts);
      },
    );

    group('when releasing more than one platform', () {
      late Releaser linuxReleaser;

      setUp(() {
        linuxReleaser = MockReleaser();
        when(() => linuxReleaser.releaseType).thenReturn(ReleaseType.linux);
        when(
          () => linuxReleaser.minimumFlutterVersion,
        ).thenReturn(Version(0, 0, 0));
        when(() => linuxReleaser.useObfuscation).thenReturn(false);
        when(linuxReleaser.assertPreconditions).thenAnswer((_) async {});
        when(linuxReleaser.assertArgsAreValid).thenAnswer((_) async {});
        when(() => argResults['platforms']).thenReturn(['android', 'linux']);
        command =
            ReleaseCommand(
                resolveReleaser: (type) =>
                    type == ReleaseType.linux ? linuxReleaser : releaser,
              )
              ..testArgResults = argResults
              ..testRunner = usageRunner();
      });

      void verifyNothingBuiltOrPublished() {
        verify(releaser.assertPreconditions).called(1);
        verifyNever(releaser.buildReleaseArtifacts);
        verifyNever(linuxReleaser.buildReleaseArtifacts);
        verifyNever(
          () => codePushClientWrapper.createRelease(
            appId: any(named: 'appId'),
            version: any(named: 'version'),
            flutterRevision: any(named: 'flutterRevision'),
            flutterVersion: any(named: 'flutterVersion'),
            platform: any(named: 'platform'),
            selectionProtocol: 3,
          ),
        );
      }

      test('builds none when a later one fails its preconditions', () async {
        when(
          linuxReleaser.assertPreconditions,
        ).thenThrow(ProcessExit(ExitCode.unavailable.code));

        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithCode(ExitCode.unavailable),
        );

        verifyNothingBuiltOrPublished();
        verify(
          () => logger.info(
            'Stopped while checking linux. Nothing was built or published.',
          ),
        ).called(1);
      });

      test('builds none when a later one rejects its arguments', () async {
        when(
          linuxReleaser.assertArgsAreValid,
        ).thenThrow(ProcessExit(ExitCode.usage.code));

        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithCode(ExitCode.usage),
        );

        verifyNothingBuiltOrPublished();
      });

      test('builds none when a later one fails flavor validation', () async {
        when(
          () => shorebirdValidator.validateFlavors(
            flavorArg: any(named: 'flavorArg'),
            releasePlatform: ReleasePlatform.linux,
          ),
        ).thenThrow(ValidationFailedException());

        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithCode(ExitCode.config),
        );

        verifyNothingBuiltOrPublished();
      });

      test('checks each once, before building the first', () async {
        when(
          releaser.buildReleaseArtifacts,
        ).thenThrow(ProcessExit(ExitCode.software.code));

        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );

        Future<void> validateFlavors(ReleasePlatform platform) =>
            shorebirdValidator.validateFlavors(
              flavorArg: any(named: 'flavorArg'),
              releasePlatform: platform,
            );
        verifyInOrder([
          releaser.assertPreconditions,
          releaser.assertArgsAreValid,
          () => validateFlavors(ReleasePlatform.android),
          linuxReleaser.assertPreconditions,
          linuxReleaser.assertArgsAreValid,
          () => validateFlavors(ReleasePlatform.linux),
          releaser.buildReleaseArtifacts,
        ]);
        // verifyInOrder consumed the one call each got.
        verifyNever(releaser.assertPreconditions);
        verifyNever(releaser.assertArgsAreValid);
        verifyNever(() => validateFlavors(ReleasePlatform.android));
        verifyNever(linuxReleaser.assertPreconditions);
        verifyNever(linuxReleaser.assertArgsAreValid);
        verifyNever(() => validateFlavors(ReleasePlatform.linux));
      });
    });

    group('when crash reporting is enabled on the app', () {
      setUp(() {
        when(
          () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
        ).thenAnswer(
          (_) async => AppMetadata(
            appId: appId,
            displayName: appDisplayName,
            crashReportingEnabled: true,
            createdAt: DateTime(2023),
            updatedAt: DateTime(2023),
          ),
        );
      });

      test('enables symbol extraction and uploads symbol artifacts', () async {
        final index = File(
          p.join(Directory.systemTemp.createTempSync().path, 'a.sbsymbols'),
        )..createSync(recursive: true);
        when(() => releaser.symbolIndexes).thenReturn({Arch.arm64: index});

        final exitCode = await runWithOverrides(command.run);
        expect(exitCode, equals(ExitCode.success.code));

        verifyInOrder([
          () => codePushClientWrapper.getApp(appId: appId),
          () => releaser.crashReportingEnabled = true,
          () => releaser.keepsSymbolIndexes = false,
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: appId,
            releaseId: release.id,
            sources: any(named: 'sources'),
            signing: any(named: 'signing'),
          ),
          () => codePushClientWrapper.createReleaseSymbols(
            appId: appId,
            releaseId: release.id,
            platform: ReleasePlatform.android,
            arch: 'aarch64',
            format: SymbolsFormat.sbsymbols,
            symbols: any(
              named: 'symbols',
              that: isA<File>().having((f) => f.path, 'path', index.path),
            ),
          ),
          releaser.deleteTempSplitDebugInfoDirectory,
        ]);
      });

      test('uploads the supplement after the artifacts', () async {
        final supplement = Directory(
          p.join(projectRoot.path, 'build', 'shorebird', 'supplement'),
        )..createSync(recursive: true);
        when(
          () => releaser.supplementArtifactSource(),
        ).thenReturn(
          ReleaseArtifactSource(
            path: supplement.path,
            packaging: ReleaseArtifactPackaging.zip,
            zipName: 'android_supplement',
            name: 'supplement',
            arch: 'android_supplement',
            platform: ReleasePlatform.android,
            canSideload: false,
          ),
        );

        await runWithOverrides(command.run);

        verifyInOrder([
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: appId,
            releaseId: release.id,
            sources: any(
              named: 'sources',
              that: isA<List<ReleaseArtifactSource>>().having(
                (sources) => sources.map((u) => u.arch),
                'archs',
                ['aab'],
              ),
            ),
            signing: any(named: 'signing'),
          ),
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: appId,
            releaseId: release.id,
            sources: any(
              named: 'sources',
              that: isA<List<ReleaseArtifactSource>>().having(
                (sources) => sources.map((u) => u.arch),
                'archs',
                ['android_supplement'],
              ),
            ),
            signing: any(named: 'signing'),
            message: 'Uploading supplement artifacts',
          ),
        ]);
      });
    });

    test('refuses legacy signing before creating an upload', () async {
      when(() => releaser.signing).thenReturn(
        const ArtifactSigningRequest(
          mode: ReleaseSigningMode.managed,
          keyId: 7,
        ),
      );
      await expectLater(
        runWithOverrides(command.run),
        throwsA(isA<UsageException>()),
      );
      verifyNever(
        () => codePushClientWrapper.uploadReleaseArtifacts(
          appId: any(named: 'appId'),
          releaseId: any(named: 'releaseId'),
          sources: any(named: 'sources'),
          signing: any(named: 'signing'),
        ),
      );
    });

    group('when the release version has no version name', () {
      setUp(() {
        when(
          () => releaser.getReleaseVersion(
            releaseArtifactRoot: any(named: 'releaseArtifactRoot'),
          ),
        ).thenAnswer((_) async => ' +4280');
      });

      test('refuses a build that differs from its sealed version', () async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(isA<UsageException>()),
        );
        verifyNever(releaser.releaseArtifactSources);
      });
    });

    test('does not warn about the version name when it has one', () async {
      await runWithOverrides(command.run);
      verifyNever(() => logger.warn(any(that: contains('no version name'))));
    });

    group("when the app's enterprise requires patch signing", () {
      setUp(() {
        when(
          () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
        ).thenAnswer(
          (_) async => AppMetadata(
            appId: appId,
            displayName: appDisplayName,
            createdAt: DateTime(2023),
            updatedAt: DateTime(2023),
            patchSigningRequired: true,
            enterpriseName: 'Acme Corp',
          ),
        );
      });

      test('refuses --no-patch-signing before building', () async {
        when(
          () => argResults[CommonArguments.patchSigningArg.name],
        ).thenReturn(false);
        for (final arg in [
          CommonArguments.publicKeyArg.name,
          CommonArguments.publicKeyCmd.name,
        ]) {
          when(() => argResults.wasParsed(arg)).thenReturn(false);
        }

        await expectLater(
          () => runWithOverrides(command.run),
          throwsA(isA<UsageException>()),
        );
        verifyNever(
          () => shorebirdFlutter.installRevisionForBuild(
            revision: any(named: 'revision'),
            releaseType: any(named: 'releaseType'),
          ),
        );
        verifyNever(() => releaser.buildReleaseArtifacts());
      });

      test('releases when patches are signed', () async {
        final exitCode = await runWithOverrides(command.run);
        expect(exitCode, equals(ExitCode.success.code));
      });
    });

    group('build history', () {
      CreateBuildRunRequest sentRun() =>
          verify(
                () => codePushClient.createBuildRun(
                  appId: appId,
                  request: captureAny(named: 'request'),
                ),
              ).captured.single
              as CreateBuildRunRequest;

      test('records the run once, when it ends, with the release it made, '
          'and never links it', () async {
        await runWithOverrides(command.run);

        final run = sentRun();
        expect(run.runId, equals('run-id'));
        expect(run.command, equals(BuildRunCommand.release));
        expect(run.platform, equals(ReleasePlatform.android));
        expect(run.outcome, equals(BuildRunOutcome.succeeded));
        expect(run.reason, isNull);
        expect(run.releaseId, equals(release.id));
        expect(run.patchId, isNull);
        expect(run.dryRun, isFalse);
        verifyNever(
          () => codePushClient.updateBuildRun(
            appId: any(named: 'appId'),
            runId: any(named: 'runId'),
            releaseId: any(named: 'releaseId'),
          ),
        );
      });

      test('records that the build check passed in the run only', () async {
        await runWithOverrides(command.run);

        expect(
          sentRun().metadata,
          equals({
            ...UpdateReleaseMetadata.forTest().toJson(),
            'build_check': {'result': 'passed'},
          }),
        );
        verifyNever(
          () => codePushClientWrapper.updateReleaseStatus(
            appId: appId,
            releaseId: release.id,
            platform: ReleasePlatform.android,
            status: ReleaseStatus.active,
            metadata: any(named: 'metadata'),
          ),
        );
      });

      test('records which check warned, and releases anyway', () async {
        when(
          () => releaseBuildCheck.checkBuilt(
            releaseType: any(named: 'releaseType'),
            path: any(named: 'path'),
            appId: any(named: 'appId'),
          ),
        ).thenThrow(
          const ReleaseBuildCheckException(
            ReleaseBuildCheckKind.engine,
            'app.aab was built without Shorebird.',
            hint: 'Not shown.',
          ),
        );

        expect(
          await runWithOverrides(command.run),
          equals(ExitCode.success.code),
        );

        expect(
          sentRun().metadata?['build_check'],
          equals({'result': 'warned', 'check': 'engine'}),
        );
        verify(
          () => logger.warn(
            "Shorebird's check of this build found a problem: app.aab was "
            'built without Shorebird.\n'
            "This is only a warning: it doesn't stop the release.",
          ),
        ).called(1);
        verifyNever(() => logger.warn(any(that: contains('Not shown'))));
      });

      test(
        'warns, and releases, when the check fails some other way',
        () async {
          when(
            () => releaseBuildCheck.checkBuilt(
              releaseType: any(named: 'releaseType'),
              path: any(named: 'path'),
              appId: any(named: 'appId'),
            ),
          ).thenThrow(StateError('bad'));

          expect(
            await runWithOverrides(command.run),
            equals(ExitCode.success.code),
          );

          expect(
            sentRun().metadata?['build_check'],
            equals({'result': 'warned', 'check': 'unreadable'}),
          );
        },
      );

      test('publishes a build whose record could not be sent', () async {
        when(
          () => codePushClient.createBuildRun(
            appId: any(named: 'appId'),
            request: any(named: 'request'),
          ),
        ).thenThrow(Exception('offline'));

        expect(
          await runWithOverrides(command.run),
          equals(ExitCode.success.code),
        );
      });

      test('records the build of --no-upload when it ends, with no '
          'release', () async {
        when(() => argResults['upload']).thenReturn(false);

        await runWithOverrides(command.run);

        final run = sentRun();
        expect(run.outcome, equals(BuildRunOutcome.succeeded));
        expect(run.releaseId, isNull);
        expect(run.metadata, equals(UpdateReleaseMetadata.forTest().toJson()));
      });

      test('records a dry run that found no issues', () async {
        when(() => argResults['dry-run']).thenReturn(true);

        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.success),
        );

        final run = sentRun();
        expect(run.outcome, equals(BuildRunOutcome.succeeded));
        expect(run.dryRun, isTrue);
        expect(run.releaseId, isNull);
        expect(run.metadata, isNotNull);
      });

      test('records a failed build', () async {
        when(
          () => releaser.buildReleaseArtifacts(),
        ).thenThrow(Exception('xcode'));

        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );

        final run = sentRun();
        expect(run.outcome, equals(BuildRunOutcome.failed));
        expect(run.reason, equals(BuildRunFailureReason.buildFailed));
      });

      test('records a failed upload, with its release', () async {
        when(
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            sources: any(named: 'sources'),
            signing: any(named: 'signing'),
          ),
        ).thenThrow(ProcessExit(ExitCode.software.code));

        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );

        final run = sentRun();
        expect(run.outcome, equals(BuildRunOutcome.failed));
        expect(run.reason, equals(BuildRunFailureReason.uploadFailed));
        expect(run.releaseId, equals(release.id));
        expect(
          run.metadata?['build_check'],
          equals({'result': 'passed'}),
        );
      });

      test('records nothing before the app is confirmed', () async {
        when(
          () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
        ).thenThrow(ProcessExit(ExitCode.software.code));

        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );

        verifyNever(
          () => codePushClient.createBuildRun(
            appId: any(named: 'appId'),
            request: any(named: 'request'),
          ),
        );
      });
    });

    test(
      'fails before building when the pinned Flutter cache cannot be prepared',
      () async {
        when(
          () => shorebirdFlutter.installRevisionForBuild(
            revision: flutterRevision,
            releaseType: ReleaseType.android,
          ),
        ).thenThrow(Exception('Cache preparation failed'));

        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithCode(ExitCode.software),
        );
        verify(
          () => logger.err(
            any(that: contains('Unable to install Flutter $flutterRevision')),
          ),
        ).called(1);
        verifyNever(releaser.buildReleaseArtifacts);
      },
    );

    group('when build fails', () {
      setUp(() {
        when(
          () => releaser.buildReleaseArtifacts(),
        ).thenThrow(Exception('oops'));
      });

      test('exits with an error saying the build failed', () async {
        await expectLater(
          () => runWithOverrides(command.run),
          exitsWithError(
            message: 'Failed to build release artifacts: Exception: oops',
            exitCode: ExitCode.software,
          ),
        );
      });

      test('passes on an exit that was already reported', () async {
        final exit = ProcessExit(ExitCode.unavailable.code);
        when(() => releaser.buildReleaseArtifacts()).thenThrow(exit);

        await expectLater(
          () => runWithOverrides(command.run),
          throwsA(same(exit)),
        );
      });

      group('when failure is an ArtifactBuildException', () {
        late ArtifactBuildException exception;

        setUp(() {
          exception = MockArtifactBuildException();
          when(() => exception.message).thenReturn('oops');
          when(() => releaser.buildReleaseArtifacts()).thenThrow(exception);
        });

        group('when a fix recommendation is provided', () {
          setUp(() {
            when(() => exception.fixRecommendation).thenReturn('fix it');
          });

          test('exits with the fix recommendation as the hint', () async {
            await expectLater(
              () => runWithOverrides(command.run),
              exitsWithError(
                message: 'oops',
                hint: 'fix it',
                exitCode: ExitCode.software,
              ),
            );
          });
        });
      });
    });

    group('--json', () {
      Future<T> runJson<T>(Future<T> Function() body) => runScoped(
        body,
        values: {isJsonModeRef.overrideWith(() => true)},
      );

      setUp(() {
        when(
          () => codePushClientWrapper.maybeGetRelease(
            appId: any(named: 'appId'),
            releaseVersion: any(named: 'releaseVersion'),
          ),
        ).thenAnswer((_) async => release);
      });

      // The release is already published by the time the refresh runs, so a
      // failure there must not turn a successful run into a failed one --
      // and getRelease, which this used to call, exits the process with a
      // message about publishing patches.
      test(
        'falls back to the release in hand when the refetch fails',
        () async {
          var calls = 0;
          when(
            () => codePushClientWrapper.maybeGetRelease(
              appId: any(named: 'appId'),
              releaseVersion: any(named: 'releaseVersion'),
            ),
          ).thenAnswer((_) async {
            // ensureVersionIsReleasable and getOrCreateRelease each look the
            // version up before the build; the refresh is the one after it.
            if (++calls <= 2) return release;
            throw ProcessExit(ExitCode.software.code);
          });

          final (:exitCode, :json) = await captureJson(
            () => runJson(() => runWithOverrides(command.run)),
          );

          expect(exitCode, equals(ExitCode.success.code));
          expect(json['status'], equals('success'));
          expect(
            (json['data'] as Map<String, dynamic>)['releases'],
            equals([release.toJson()]),
          );
        },
      );

      test('emits the current release record after staging', () async {
        final finalized = Release(
          id: release.id,
          appId: release.appId,
          version: release.version,
          flutterRevision: release.flutterRevision,
          displayName: release.displayName,
          platforms: const {
            ReleasePlatform.android: ReleasePlatformDetails(
              status: ReleaseStatus.draft,
            ),
          },
          selectionProtocol: 3,
          createdAt: release.createdAt,
          updatedAt: release.updatedAt,
        );
        when(
          () => codePushClientWrapper.maybeGetRelease(
            appId: any(named: 'appId'),
            releaseVersion: any(named: 'releaseVersion'),
          ),
        ).thenAnswer((_) async => finalized);

        final (:exitCode, :json) = await captureJson(
          () => runJson(() => runWithOverrides(command.run)),
        );

        expect(exitCode, equals(ExitCode.success.code));
        expect(json['status'], equals('success'));
        expect(
          json['data'],
          equals({
            'app_id': appId,
            'platforms': ['android'],
            'releases': [finalized.toJson()],
          }),
        );
      });

      test('emits nothing but the envelope on stdout', () async {
        // Human progress lines are still logged; the runner routes them to
        // stderr in JSON mode. Here the logger is a mock, so the check is
        // that the command itself writes only the envelope.
        await captureJson(
          () => runJson(() => runWithOverrides(command.run)),
        );
      });

      group('with --dry-run', () {
        setUp(() {
          when(() => argResults['dry-run']).thenReturn(true);
        });

        test('emits what would have been released', () async {
          final captured = <String>[];
          await expectLater(
            captureStdout(
              () => runJson(() => runWithOverrides(command.run)),
              captured: captured,
            ),
            exitsWithCode(ExitCode.success),
          );

          expect(captured, hasLength(1));
          final envelope = jsonDecode(captured.single) as Map<String, dynamic>;
          expect(envelope['status'], equals('success'));
          expect(
            envelope['data'],
            equals({
              'dry_run': true,
              'app_id': appId,
              'platform': 'android',
              'release_version': release.version,
              'flutter_revision': flutterRevision,
            }),
          );
          verifyNever(() => logger.info('No issues detected.'));
        });
      });
    });

    group('with --no-upload', () {
      File manifestAt(String name) =>
          File(p.join(projectRoot.path, 'build', 'shorebird', name));

      setUp(() {
        when(() => argResults['upload']).thenReturn(false);
      });

      test('rejects patch groups without publishing', () async {
        when(() => argResults['patch-group']).thenReturn(['stable']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (error) => error.message,
              'message',
              contains('--patch-group requires publishing'),
            ),
          ),
        );
      });

      test('rejects blank and excess patch groups', () async {
        when(() => argResults['patch-group']).thenReturn(['  ']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (error) => error.message,
              'message',
              contains('--patch-group cannot be empty'),
            ),
          ),
        );

        when(
          () => argResults['patch-group'],
        ).thenReturn(List.generate(11, (index) => 'group-$index'));
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (error) => error.message,
              'message',
              contains('at most 10 groups'),
            ),
          ),
        );
      });

      test('writes the manifest instead of publishing', () async {
        expect(
          await runWithOverrides(command.run),
          equals(ExitCode.success.code),
        );

        verifyNever(
          () => codePushClientWrapper.createRelease(
            appId: any(named: 'appId'),
            version: any(named: 'version'),
            flutterRevision: any(named: 'flutterRevision'),
            flutterVersion: any(named: 'flutterVersion'),
            platform: any(named: 'platform'),
          ),
        );
        verifyNever(
          () => codePushClientWrapper.updateReleaseStatus(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            platform: any(named: 'platform'),
            status: any(named: 'status'),
            metadata: any(named: 'metadata'),
          ),
        );
        verifyNever(
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            sources: any(named: 'sources'),
            signing: any(named: 'signing'),
          ),
        );
        verifyNever(() => releaseBuildCheck.check(any()));

        final manifestFile = manifestAt('release-android.json');
        final manifest = ReleaseManifest.read(manifestFile);
        expect(manifest.appId, equals(appId));
        expect(manifest.flavor, isNull);
        expect(manifest.releaseType, equals(ReleaseType.android));
        expect(manifest.releaseVersion, equals(releaseVersion));
        expect(manifest.flutterRevision, equals(flutterRevision));
        expect(manifest.flutterVersion, equals(flutterVersionString));
        expect(
          manifest.metadata,
          equals(UpdateReleaseMetadata.forTest().toJson()),
        );
        expect(manifest.artifacts.single.path, equals(aab.path));
        expect(manifest.dartCode, equals({'arm64-v8a': 'code'}));
        expect(manifest.signing, isNull);
        // The build is in the app's build history, not yet linked to a
        // release.
        expect(manifest.buildRunId, equals(1));
        verifyNever(
          () => codePushClient.updateBuildRun(
            appId: any(named: 'appId'),
            runId: any(named: 'runId'),
            releaseId: any(named: 'releaseId'),
          ),
        );

        verify(
          () => logger.success(
            any(that: contains(p.relative(manifestFile.path))),
          ),
        ).called(1);
        // Printed once it is published.
        verifyNever(() => logger.info(postReleaseInstructions));
        verify(artifactBuilder.writeBuildTraceSummary).called(1);
        // The build check of a plain release is not run.
        verifyNever(
          () => releaseBuildCheck.checkBuilt(
            releaseType: any(named: 'releaseType'),
            path: any(named: 'path'),
            appId: any(named: 'appId'),
          ),
        );
      });

      group('with --export-dir', () {
        late Directory export;

        setUp(() {
          export = Directory(p.join(projectRoot.path, 'export'));
          when(
            () => argResults.option('export-dir'),
          ).thenReturn(export.path);
        });

        test('copies the build and its manifest into the directory', () async {
          expect(
            await runWithOverrides(command.run),
            equals(ExitCode.success.code),
          );

          final exported = ReleaseManifest.read(
            ReleaseManifest.find(export.path),
          );
          expect(exported.root, equals('.'));
          expect(exported.baseDirectory.path, equals(export.absolute.path));
          expect(
            File(exported.filesToSign.single).readAsBytesSync(),
            equals(aab.readAsBytesSync()),
          );
          // The project's manifest is written too.
          expect(manifestAt('release-android.json').existsSync(), isTrue);
          verify(
            () => logger.success(
              any(that: contains(p.relative(exported.file.path))),
            ),
          ).called(1);
        });

        test('refuses a directory that is not empty', () async {
          File(p.join(export.path, 'old.txt')).createSync(recursive: true);
          await expectLater(
            runWithOverrides(command.run),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains('is not empty'),
              ),
            ),
          );
          verifyNever(() => releaser.buildReleaseArtifacts());
        });

        test('takes an empty directory', () async {
          export.createSync(recursive: true);
          expect(
            await runWithOverrides(command.run),
            equals(ExitCode.success.code),
          );
        });

        test('refuses several platforms', () async {
          when(() => argResults['platforms']).thenReturn(['android', 'ios']);
          await expectLater(
            runWithOverrides(command.run),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains('--export-dir exports one platform at a time'),
              ),
            ),
          );
          verifyNever(() => releaser.buildReleaseArtifacts());
        });

        test('empties the directory again when the export fails', () async {
          when(() => releaser.releaseArtifactSources()).thenAnswer(
            (_) async => [
              ReleaseArtifactSource(
                path: aab.path,
                name: 'aab',
                arch: 'aab',
                platform: ReleasePlatform.android,
                canSideload: true,
              ),
              ReleaseArtifactSource(
                path: p.join(projectRoot.path, 'build', 'missing.txt'),
                name: 'missing',
                arch: 'missing',
                platform: ReleasePlatform.android,
                canSideload: false,
              ),
            ],
          );
          await expectLater(
            runWithOverrides(command.run),
            throwsA(
              isA<CommandError>().having(
                (e) => e.message,
                'message',
                startsWith('Could not export the build to ${export.path}'),
              ),
            ),
          );
          expect(export.listSync(), isEmpty);
        });

        test('refuses it without --no-upload', () async {
          when(() => argResults['upload']).thenReturn(true);
          await expectLater(
            runWithOverrides(command.run),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains('--export-dir needs --no-upload'),
              ),
            ),
          );
          verifyNever(() => releaser.buildReleaseArtifacts());
        });
      });

      test('keeps the symbol indexes in the build', () async {
        await runWithOverrides(command.run);
        verify(() => releaser.keepsSymbolIndexes = true).called(1);
      });

      test(
        'records the target, and names the manifest after the release type',
        () async {
          when(() => argResults['target']).thenReturn('lib/main_dev.dart');
          when(() => shorebirdEnv.androidPackageName).thenReturn('com.example');
          when(() => releaser.releaseType).thenReturn(ReleaseType.aar);
          await runWithOverrides(command.run);
          final manifest = ReleaseManifest.read(manifestAt('release-aar.json'));
          expect(manifest.target, equals('lib/main_dev.dart'));
          expect(manifest.releaseType, equals(ReleaseType.aar));
        },
      );

      // The tests run on a posix host, where paths have `/` separators,
      // so a Windows path with `\` is quoted directly.
      group('a Windows path', () {
        String quoteOnWindows(String path) => runScoped(
          () => ReleaseCommand.shellQuote(path),
          values: {
            platformRef.overrideWith(
              () => TestNativePlatform(
                operatingSystem: NativePlatform.windows,
                operatingSystemVersion: 'test',
                environment: {},
              ),
            ),
          },
        );

        test('is left alone when it needs no quotes', () {
          expect(
            quoteOnWindows(r'build\shorebird\release-android.json'),
            equals(r'build\shorebird\release-android.json'),
          );
          expect(
            quoteOnWindows(r'C:\app\build\shorebird\release-android.json'),
            equals(r'C:\app\build\shorebird\release-android.json'),
          );
        });

        test('is quoted when it has a space', () {
          expect(
            quoteOnWindows(r'My App\build\shorebird\release-android.json'),
            equals(r'"My App\build\shorebird\release-android.json"'),
          );
        });
      });
      test('lists the symbol indexes where the build left them, with their '
          'hashes', () async {
        final index =
            File(
                p.join(
                  projectRoot.path,
                  'build',
                  'shorebird',
                  'symbols',
                  'app.android-arm64.sbsymbols',
                ),
              )
              ..createSync(recursive: true)
              ..writeAsStringSync('index');
        when(() => releaser.symbolIndexes).thenReturn({Arch.arm64: index});
        await runWithOverrides(command.run);
        final manifest = ReleaseManifest.read(
          manifestAt('release-android.json'),
        );
        expect(manifest.symbols.single.arch, equals('aarch64'));
        expect(manifest.symbols.single.path, equals(index.path));
        expect(
          manifest.symbols.single.sha256,
          equals(await ReleaseManifest.sha256OfFile(index)),
        );
        expect(index.existsSync(), isTrue);
        verify(releaser.deleteTempSplitDebugInfoDirectory).called(1);
      });

      test(
        'copies a symbol index from a --split-debug-info outside the '
        'project into build/shorebird/symbols, so it can be published',
        () async {
          final outside = Directory.systemTemp.createTempSync();
          final index = File(
            p.join(outside.path, 'app.android-arm64.sbsymbols'),
          )..writeAsStringSync('index');
          when(() => releaser.symbolIndexes).thenReturn({Arch.arm64: index});

          await runWithOverrides(command.run);

          final manifest = ReleaseManifest.read(
            manifestAt('release-android.json'),
          );
          final kept = File(
            p.join(
              projectRoot.path,
              'build',
              'shorebird',
              'symbols',
              'app.android-arm64.sbsymbols',
            ),
          );
          expect(manifest.symbols.single.path, equals(kept.path));
          expect(kept.readAsStringSync(), equals('index'));
          expect(
            manifest.symbols.single.sha256,
            equals(await ReleaseManifest.sha256OfFile(kept)),
          );
        },
      );

      group('when an earlier build left a manifest', () {
        late File earlier;

        setUp(() {
          earlier = manifestAt('release-android.dev.json');
          ReleaseManifest(
            file: earlier,
            appId: appId,
            flavor: 'dev',
            releaseType: ReleaseType.android,
            releaseVersion: releaseVersion,
            flutterRevision: flutterRevision,
            shorebirdVersion: '1.0.0',
            metadata: const {},
            artifacts: [
              ReleaseArtifactSource(
                path: aab.path,
                name: 'aab',
                arch: 'aab',
                platform: ReleasePlatform.android,
                canSideload: true,
              ),
            ],
            signing: const ArtifactSigningRequest(
              mode: ReleaseSigningMode.unsigned,
            ),
            dartCode: const {},
          ).write();
          // Not a manifest: ignored.
          manifestAt('notes.json').writeAsStringSync('{}');
        });

        test('warns that it can no longer be published when this build '
            'replaced files it lists', () async {
          await runWithOverrides(command.run);

          verify(
            () => logger.warn(
              'This build replaced files that an earlier build lists, so it '
              'can no longer be published:\n'
              '  ${p.relative(earlier.path)}\n'
              'Build and publish one release at a time.',
            ),
          ).called(1);
        });

        test('says nothing when they share no file', () async {
          final other = File(p.join(projectRoot.path, 'other.aab'))
            ..createSync();
          when(() => releaser.releaseArtifactSources()).thenAnswer(
            (_) async => [
              ReleaseArtifactSource(
                path: other.path,
                name: 'aab',
                arch: 'aab',
                platform: ReleasePlatform.android,
                canSideload: true,
              ),
            ],
          );

          await runWithOverrides(command.run);

          verifyNever(
            () =>
                logger.warn(any(that: contains('can no longer be published'))),
          );
        });
      });

      test('copies nothing out of the build', () async {
        await runWithOverrides(command.run);
        expect(
          Directory(
            p.join(projectRoot.path, 'build', 'shorebird'),
          ).listSync().map((e) => p.basename(e.path)),
          unorderedEquals(['release-android.json', 'release-record']),
        );
      });

      test('names a Windows manifest after its architecture', () async {
        platformEnvironment!
          ..remove(androidSigningCertEnvironmentVariable)
          ..[windowsSigningCertEnvironmentVariable] = 'a' * 64;
        when(() => releaser.releaseType).thenReturn(ReleaseType.windows);
        when(() => releaser.manifestNameSuffix).thenReturn('arm64');
        await runWithOverrides(command.run);
        expect(manifestAt('release-windows-arm64.json').existsSync(), isTrue);
      });

      test('names the manifest after the flavor', () async {
        when(() => argResults['flavor']).thenReturn('internal');
        await runWithOverrides(command.run);
        expect(
          manifestAt('release-android.internal.json').existsSync(),
          isTrue,
        );
      });

      test('records the post-release instructions', () async {
        await runWithOverrides(command.run);
        expect(
          ReleaseManifest.read(
            manifestAt('release-android.json'),
          ).postReleaseInstructions,
          equals(postReleaseInstructions),
        );
      });

      test('hashes the supplement, where it was assembled', () async {
        final supplement = Directory(
          p.join(projectRoot.path, 'build', 'android', 'shorebird'),
        );
        when(
          () => releaser.supplementArtifactSource(),
        ).thenAnswer((_) {
          File(p.join(supplement.path, 'map.json'))
            ..createSync(recursive: true)
            ..writeAsStringSync('{}');
          return ReleaseArtifactSource(
            path: supplement.path,
            packaging: ReleaseArtifactPackaging.zip,
            zipName: 'android_supplement',
            name: 'supplement',
            arch: 'android_supplement',
            platform: ReleasePlatform.android,
            canSideload: false,
          );
        });
        await runWithOverrides(command.run);
        final manifest = ReleaseManifest.read(
          manifestAt('release-android.json'),
        );
        expect(manifest.supplement?.path, equals(supplement.path));
        expect(
          manifest.supplementSha256,
          equals(await ReleaseManifest.sha256OfDirectory(supplement)),
        );
      });

      test('emits the manifests with --json', () async {
        final (:exitCode, :json) = await captureJson(
          () => runScoped(
            () => runWithOverrides(command.run),
            values: {isJsonModeRef.overrideWith(() => true)},
          ),
        );
        expect(exitCode, equals(ExitCode.success.code));
        expect(
          json['data'],
          equals({
            'app_id': appId,
            'platforms': ['android'],
            'manifests': [
              {
                'platform': 'android',
                'release_type': 'android',
                'release_version': releaseVersion,
                'path': manifestAt('release-android.json').path,
                'files_to_sign': ['build/app/app-release.aab'],
              },
            ],
          }),
        );
      });

      test('exits when the build cannot be read', () async {
        when(
          () => releaseBuildCheck.probe(
            releaseType: any(named: 'releaseType'),
            path: any(named: 'path'),
            version: any(named: 'version'),
          ),
        ).thenThrow(
          const ReleaseBuildCheckException(
            ReleaseBuildCheckKind.unreadable,
            'Could not read it.',
          ),
        );
        await expectLater(
          runWithOverrides(command.run),
          exitsWithError(
            message: 'Could not read it.',
            hint: contains("records the build's compiled Dart code"),
            exitCode: ExitCode.software,
          ),
        );
      });

      test('exits when the manifest cannot be written', () async {
        // A directory where the manifest should be.
        Directory(
          p.join(
            projectRoot.path,
            'build',
            'shorebird',
            'release-android.json',
          ),
        ).createSync(recursive: true);
        await expectLater(
          runWithOverrides(command.run),
          exitsWithError(
            message: startsWith('Could not write the release manifest'),
            exitCode: ExitCode.software,
          ),
        );
      });

      test('cannot be combined with --dry-run', () async {
        when(() => argResults['dry-run']).thenReturn(true);
        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.usage),
        );
        verify(
          () => logger.err(
            any(that: contains('--dry-run and --no-upload cannot be used')),
          ),
        ).called(1);
      });
    });

    test(
      'rejects unauthenticated manifest uploads before accessing the app',
      () async {
        when(() => argResults.option('upload-from')).thenReturn('export');
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (error) => error.message,
              'message',
              contains('Protocol 3 cannot authenticate'),
            ),
          ),
        );
        verifyNever(
          () => codePushClientWrapper.getApp(appId: any(named: 'appId')),
        );
        verifyNever(releaser.assertPreconditions);
      },
    );

    group('when dry-run is specified', () {
      setUp(() {
        when(() => argResults['dry-run']).thenReturn(true);
      });

      test('does not publish release', () async {
        await expectLater(
          runWithOverrides(command.run),
          exitsWithCode(ExitCode.success),
        );

        verify(() => logger.info('No issues detected.')).called(1);

        verifyNever(
          () => codePushClientWrapper.createRelease(
            appId: appId,
            version: any(named: 'version'),
            flutterRevision: any(named: 'flutterRevision'),
            platform: any(named: 'platform'),
            selectionProtocol: 3,
          ),
        );
      });
    });

    group('when flavor and target are provided', () {
      const flavor = 'test-flavor';
      const target = 'test-target';

      setUp(() {
        when(() => argResults['flavor']).thenReturn(flavor);
        when(() => argResults['target']).thenReturn(target);
      });

      test('executes commands in order, completes successfully', () async {
        final exitCode = await runWithOverrides(command.run);
        expect(exitCode, equals(ExitCode.success.code));

        verifyInOrder([
          releaser.assertPreconditions,
          releaser.assertArgsAreValid,
          () => shorebirdValidator.validateFlavors(
            flavorArg: flavor,
            releasePlatform: ReleasePlatform.android,
          ),
          () => codePushClientWrapper.getApp(appId: appId),
          () => logger.info(
            'Building $artifactDisplayName with Flutter $flutterRevision',
          ),
          () => releaser.buildReleaseArtifacts(),
          () => releaser.getReleaseVersion(
            releaseArtifactRoot: any(named: 'releaseArtifactRoot'),
          ),
          () => codePushClientWrapper.uploadReleaseArtifacts(
            appId: appId,
            releaseId: release.id,
            sources: any(named: 'sources'),
            signing: any(named: 'signing'),
          ),
          () => logger.success('''

✅ Staged Release ${release.version}!'''),
          () => logger.info(postReleaseInstructions),
        ]);
      });

      group('when flavor validation fails', () {
        setUp(() {
          when(
            () => shorebirdValidator.validateFlavors(
              flavorArg: any(named: 'flavorArg'),
              releasePlatform: any(named: 'releasePlatform'),
            ),
          ).thenThrow(
            ValidationFailedException(
              message: 'Flavors are not supported on this platform.',
            ),
          );
        });

        test('exits with code 78 (config)', () async {
          await expectLater(
            () => runWithOverrides(command.run),
            exitsWithCode(ExitCode.config),
          );
        });

        test('carries the flavor failure for the runner to report as '
            'precondition_failed', () async {
          await expectLater(
            () => runWithOverrides(command.run),
            throwsA(
              isA<PreconditionFailedExit>().having(
                (e) => e.failure.message,
                'failure.message',
                'Flavors are not supported on this platform.',
              ),
            ),
          );
        });
      });
    });

    group('when there is an existing release with the same version', () {
      late Release existingRelease;
      setUp(() {
        existingRelease = release;
        when(
          () => codePushClientWrapper.maybeGetRelease(
            appId: appId,
            releaseVersion: releaseVersion,
          ),
        ).thenAnswer((_) async => existingRelease);
      });

      group('when the release uses a different version of Flutter', () {
        setUp(() {
          existingRelease = Release(
            id: 0,
            appId: appId,
            version: releaseVersion,
            flutterRevision: 'different',
            flutterVersion: '3.12.1',
            displayName: '1.2.3+1',
            platforms: const {},
            selectionProtocol: 3,
            createdAt: DateTime(2023),
            updatedAt: DateTime(2023),
          );

          when(
            () => shorebirdFlutter.getVersionForRevision(
              flutterRevision: flutterRevision,
            ),
          ).thenAnswer((_) async => flutterVersionString);

          when(
            () => shorebirdFlutter.formatVersion(
              revision: flutterRevision,
              version: flutterVersionString,
            ),
          ).thenReturn('3.12.1');
          when(
            () => shorebirdFlutter.formatVersion(
              revision: existingRelease.flutterRevision,
              version: existingRelease.flutterVersion,
            ),
          ).thenReturn('3.12.1');
        });

        test(
          'exits with an error naming the existing release Flutter',
          () async {
            await expectLater(
              () => runWithOverrides(command.run),
              exitsWithError(
                message: allOf(
                  startsWith('Release $releaseVersion was built with Flutter'),
                  endsWith(
                    'All platforms of a release must use the same Flutter.',
                  ),
                ),
                hint: startsWith(
                  'Use the production toolchain pinned to different,',
                ),
                exitCode: ExitCode.software,
              ),
            );
          },
        );
      });

      group('when the release uses the same version of Flutter', () {
        test('completes successfully', () async {
          expect(
            await runWithOverrides(command.run),
            equals(ExitCode.success.code),
          );
          // Checked once, right after the build, as on main.
          verify(
            () => codePushClientWrapper.ensureReleaseIsNotActive(
              release: any(named: 'release'),
              platform: ReleasePlatform.android,
            ),
          ).called(1);
        });
      });
    });

    group('when no platform argument is provided', () {
      setUp(() {
        when(() => argResults['platforms']).thenReturn(const <String>[]);
        command.testRunner = usageRunner();
      });

      test('throws a usage exception listing the valid platforms', () async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '''
No platform was provided.
Valid platforms: aar, android, ios, ios-framework, linux, macos, windows''',
            ),
          ),
        );
      });
    });

    group('when the platform argument is invalid', () {
      setUp(() {
        when(() => argResults.wasParsed('platforms')).thenReturn(false);
        when(() => argResults.arguments).thenReturn(['list']);
        when(() => argResults.rest).thenReturn(['list']);
        command.testRunner = usageRunner(commands: {});
      });

      test('throws a usage exception without a subcommand hint', () async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '''
Invalid platform: "list".
Valid platforms: aar, android, ios, ios-framework, linux, macos, windows''',
            ),
          ),
        );
      });
    });

    group('when a version is given as a positional', () {
      void stubArgs(List<String> args) {
        when(() => argResults.wasParsed('platforms')).thenReturn(false);
        when(() => argResults.arguments).thenReturn(args);
        when(() => argResults.rest).thenReturn(args);
      }

      setUp(() {
        command.testRunner = usageRunner();
      });

      test('suggests --build-name and --build-number for android', () async {
        stubArgs(['android', '1.0.0+1']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '''
Unexpected argument: "1.0.0+1".
Did you mean --build-name=1.0.0 --build-number=1?''',
            ),
          ),
        );
      });

      test('suggests --build-name alone without a build number', () async {
        stubArgs(['android', '1.0.0']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '''
Unexpected argument: "1.0.0".
Did you mean --build-name=1.0.0?''',
            ),
          ),
        );
      });

      test('suggests --release-version for aar', () async {
        stubArgs(['aar', '1.0.0+1']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              '''
Unexpected argument: "1.0.0+1".
Did you mean --release-version=1.0.0+1?''',
            ),
          ),
        );
      });

      test('suggests --release-version for ios-framework', () async {
        stubArgs(['ios-framework', '1.0.0+1']);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('--release-version=1.0.0+1'),
            ),
          ),
        );
      });
    });

    group('when a .dart target is given as a positional', () {
      setUp(() {
        when(() => argResults.wasParsed('platforms')).thenReturn(false);
        when(() => argResults.wasParsed('target')).thenReturn(false);
        when(
          () => argResults.arguments,
        ).thenReturn(['android', 'lib/main_prod.dart']);
        when(
          () => argResults.rest,
        ).thenReturn(['android', 'lib/main_prod.dart']);
        command.testRunner = usageRunner();
      });

      test('uses it as the target and says so', () {
        expect(
          runWithOverrides(() => command.target),
          equals('lib/main_prod.dart'),
        );
        verify(
          () => logger.info(
            'Using lib/main_prod.dart as the target '
            '(--target lib/main_prod.dart).',
          ),
        ).called(1);
      });

      test('throws a usage exception when --target is also given', () {
        when(() => argResults.wasParsed('target')).thenReturn(true);
        when(() => argResults['target']).thenReturn('lib/main.dart');
        expect(
          () => runWithOverrides(() => command.target),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              'Both --target lib/main.dart and the positional '
                  'lib/main_prod.dart name a target. Pass only one.',
            ),
          ),
        );
      });
    });

    group('--patch-signing', () {
      test('is on by default', () {
        expect(
          command.argParser.parse([])[CommonArguments.patchSigningArg.name],
          isTrue,
        );
      });

      test('is turned off by --no-patch-signing', () {
        expect(
          command.argParser.parse([
            '--no-patch-signing',
          ])[CommonArguments.patchSigningArg.name],
          isFalse,
        );
      });
    });

    group('printReleaseSummary', () {
      Future<void> printSummary(ReleaseSigningMode mode) async =>
          runWithOverrides(
            () => command.printReleaseSummary(
              app: appMetadata,
              manifest: ReleaseManifest(
                file: File('release-android.json'),
                appId: appId,
                releaseType: ReleaseType.android,
                releaseVersion: '1.0.0+1',
                flutterRevision: 'deadbeef',
                shorebirdVersion: '1.0.0',
                metadata: const {},
                artifacts: const [],
                signing: ArtifactSigningRequest(mode: mode),
                dartCode: const {},
              ),
            ),
          );

      for (final (mode, description) in [
        (ReleaseSigningMode.managed, 'Shorebird-managed key'),
        (ReleaseSigningMode.customer, 'your key'),
      ]) {
        test('describes $mode patch signing', () async {
          await printSummary(mode);

          verify(
            () => logger.info(
              any(
                that: contains(
                  '🔏 Patch Signing: ${lightCyan.wrap(description)}',
                ),
              ),
            ),
          ).called(1);
        });
      }

      test('says patch signing is off for an unsigned release', () async {
        await printSummary(ReleaseSigningMode.unsigned);

        verify(
          () => logger.info(
            any(that: contains('🔏 Patch Signing: ${yellow.wrap('off')}')),
          ),
        ).called(1);
      });
    });

    test(
      'protocol 2 compiled scope cannot use a different built release version',
      () {
        when(() => releaser.releaseType).thenReturn(ReleaseType.macos);
        when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
          const ShorebirdYaml(
            appId: appId,
            selectionProtocol: 2,
            aotPatchRuntimeMode: 'dart-bytecode-interpreter',
            aotPatchAppBuildId: '1.0.0+1',
          ),
        );
        expect(
          () => runScoped(
            () => command.assertCompiledReleaseVersion(releaser, '1.0.0+2'),
            values: {shorebirdEnvRef.overrideWith(() => shorebirdEnv)},
          ),
          throwsA(isA<UsageException>()),
        );
        runScoped(
          () => command.assertCompiledReleaseVersion(releaser, '1.0.0+1'),
          values: {shorebirdEnvRef.overrideWith(() => shorebirdEnv)},
        );
      },
    );

    group('assertReleaseRuntimeConfiguration', () {
      const baseline = {
        'app_id': appId,
        'aot_patch_runtime_mode': 'dart-bytecode-interpreter',
        'aot_patch_base_flavor_id': 'free',
        'aot_patch_base_license_type': 'free',
        'aot_patch_sdk_hash': 'sdk-hash',
        'aot_patch_base_snapshot_hash':
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        'aot_patch_key_id': 'app-owned-provider-key',
      };
      setUp(() {
        when(() => releaser.releaseType).thenReturn(ReleaseType.ios);
        when(
          () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
        ).thenReturn(false);
        when(
          () => argResults.wasParsed(CommonArguments.publicKeyCmd.name),
        ).thenReturn(false);
        when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(ShorebirdYaml.fromJson(baseline));
      });
      test('macOS requires full replacement and explicit architecture', () {
        when(() => releaser.releaseType).thenReturn(ReleaseType.macos);
        when(() => argResults.wasParsed(any())).thenReturn(false);
        when(
          () => argResults.rest,
        ).thenReturn(['--target-platform=darwin-arm64']);
        final full = {...baseline, 'aot_patch_full_replacement': true};
        when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(ShorebirdYaml.fromJson(full));
        runWithOverrides(
          () => command.assertReleaseRuntimeConfiguration(releaser),
        );
        for (final configuration in [
          {...full, 'aot_patch_full_replacement': false},
          {...full, 'aot_patch_structural_updates': true},
          {...full, 'aot_patch_runtime_mode': 'native-aot'},
        ]) {
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(
            ShorebirdYaml(
              appId: appId,
              aotPatchRuntimeMode:
                  configuration['aot_patch_runtime_mode']! as String,
              aotPatchFullReplacement:
                  configuration['aot_patch_full_replacement']! as bool,
              aotPatchStructuralUpdates:
                  configuration['aot_patch_structural_updates'] as bool?,
            ),
          );
          expect(
            () => runWithOverrides(
              () => command.assertReleaseRuntimeConfiguration(releaser),
            ),
            throwsA(isA<UsageException>()),
          );
        }
        when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(ShorebirdYaml.fromJson(full));
        when(() => releaser.useObfuscation).thenReturn(true);
        expect(
          () => runWithOverrides(
            () => command.assertReleaseRuntimeConfiguration(releaser),
          ),
          throwsA(isA<UsageException>()),
        );
      });
      test(
        'accepts measured baseline policy without future target restrictions',
        () {
          runWithOverrides(
            () => command.assertReleaseRuntimeConfiguration(releaser),
          );
        },
      );
      for (final field in [
        'aot_patch_base_flavor_id',
        'aot_patch_base_license_type',
        'aot_patch_key_id',
      ]) {
        test('rejects missing $field before building', () {
          final config = {...baseline}..remove(field);
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(ShorebirdYaml.fromJson(config));
          expect(
            () => runWithOverrides(
              () => command.assertReleaseRuntimeConfiguration(releaser),
            ),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains(field),
              ),
            ),
          );
        });
      }
      test('rejects a native artifact hash with invalid SHA-256 format', () {
        final config = {
          ...baseline,
          'aot_patch_base_snapshot_hash': 'native-path',
        };
        when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(ShorebirdYaml.fromJson(config));
        expect(
          () => runWithOverrides(
            () => command.assertReleaseRuntimeConfiguration(releaser),
          ),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('64 hexadecimal'),
            ),
          ),
        );
      });
      test('rejects obfuscation before building an interpreter release', () {
        when(() => releaser.useObfuscation).thenReturn(true);
        expect(
          () => runWithOverrides(
            () => command.assertReleaseRuntimeConfiguration(releaser),
          ),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('Remove --obfuscate'),
            ),
          ),
        );
      });

      test(
        'derives SDK and bytecode hashes when source overrides are absent',
        () {
          final config = {...baseline}
            ..remove('aot_patch_sdk_hash')
            ..remove('aot_patch_base_snapshot_hash');
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(ShorebirdYaml.fromJson(config));
          runWithOverrides(
            () => command.assertReleaseRuntimeConfiguration(releaser),
          );
        },
      );
    });

    group('assertArgsAreValid', () {
      for (final value in ['-1', 'lots', '1.5', '']) {
        test('rejects --dd-max-bytes "$value"', () async {
          when(
            () => argResults[CommonArguments.ddMaxBytesArg.name],
          ).thenReturn(value);
          await expectLater(
            () => runWithOverrides(
              () => command.assertArgsAreValid(MockReleaser()),
            ),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                '--dd-max-bytes must be a non-negative integer (got $value).',
              ),
            ),
          );
        });
      }
      test('calls releaser.assertArgsAreValid', () async {
        await runWithOverrides(() => command.assertArgsAreValid(releaser));
        verify(releaser.assertArgsAreValid).called(1);
      });

      test('exits with code 64 if flutter version is not supported', () async {
        platformEnvironment!.remove(androidSigningCertEnvironmentVariable);
        final releaser = MockReleaser();
        when(
          () => releaser.releaseType,
        ).thenReturn(ReleaseType.iosFramework);
        when(releaser.assertArgsAreValid).thenAnswer((_) async => {});
        final laterFlutterVersion = Version(3, 23, 0);
        expect(laterFlutterVersion, greaterThan(flutterVersion));
        when(
          () => releaser.minimumFlutterVersion,
        ).thenReturn(laterFlutterVersion);
        await expectLater(
          () => runWithOverrides(() => command.assertArgsAreValid(releaser)),
          exitsWithCode(ExitCode.usage),
        );
        verify(
          () => logger.err('''
At least Flutter $laterFlutterVersion is required to release with `ios-framework`.
For more information see: ${supportedFlutterVersionsUrl.toLink()}'''),
        ).called(1);
      });

      group('when obfuscating below the obfuscation map floor', () {
        late MockReleaser releaser;
        final oldFlutterVersion = Version(3, 38, 9);

        setUp(() {
          expect(oldFlutterVersion, lessThan(minimumObfuscationFlutterVersion));
          releaser = MockReleaser();
          when(() => releaser.useObfuscation).thenReturn(true);
          when(
            () => releaser.minimumFlutterVersion,
          ).thenReturn(Version(0, 0, 0));
          when(releaser.assertArgsAreValid).thenAnswer((_) async => {});
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => oldFlutterVersion);
        });

        test('exits for iOS, whose patches link against the release', () async {
          platformEnvironment!.remove(androidSigningCertEnvironmentVariable);
          when(() => releaser.releaseType).thenReturn(ReleaseType.ios);
          await expectLater(
            () => runWithOverrides(() => command.assertArgsAreValid(releaser)),
            exitsWithCode(ExitCode.unavailable),
          );
          verify(
            () => logger.err(
              'Obfuscation on iOS requires Flutter '
              '$minimumObfuscationFlutterVersion or later '
              '(current: $oldFlutterVersion).',
            ),
          ).called(1);
        });

        test('allows Android, whose patches are complete snapshots', () async {
          when(() => releaser.releaseType).thenReturn(ReleaseType.android);
          await runWithOverrides(() => command.assertArgsAreValid(releaser));
          verify(releaser.assertArgsAreValid).called(1);
        });

        test('checks the CLI pin when no --flutter-version is given', () async {
          platformEnvironment!.remove(androidSigningCertEnvironmentVariable);
          when(() => releaser.releaseType).thenReturn(ReleaseType.ios);
          await expectLater(
            () => runWithOverrides(() => command.assertArgsAreValid(releaser)),
            exitsWithCode(ExitCode.unavailable),
          );
          verify(
            () => shorebirdFlutter.resolveFlutterVersion(flutterRevision),
          );
        });
      });
    });

    group('releaseMetadata', () {
      group('when a public key is provided', () {
        setUp(() {
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
          ).thenReturn(true);
        });

        test('completes successfully', () async {
          await runWithOverrides(() => command.releaseMetadata(releaser));
          verify(
            () => releaser.updatedReleaseMetadata(
              any(
                that: isA<UpdateReleaseMetadata>().having(
                  (metadata) => metadata.includesPublicKey,
                  'includesPublicKey',
                  isTrue,
                ),
              ),
            ),
          ).called(1);
        });
      });

      group('when no public key is provided', () {
        setUp(() {
          when(
            () => argResults.wasParsed(CommonArguments.publicKeyArg.name),
          ).thenReturn(false);
        });

        test('completes successfully', () async {
          await runWithOverrides(() => command.releaseMetadata(releaser));
          verify(
            () => releaser.updatedReleaseMetadata(
              any(
                that: isA<UpdateReleaseMetadata>().having(
                  (metadata) => metadata.includesPublicKey,
                  'includesPublicKey',
                  isFalse,
                ),
              ),
            ),
          ).called(1);
        });
      });
    });
  });

  test('ReleaseCommand accepts flutter build options without --', () {
    final results = ReleaseCommand().argParser.parse([
      'android',
      '--no-tree-shake-icons',
      '-D',
      'FOO=a,b',
      '-P',
      'key=value',
    ]);
    expect(results.forwardedArgs, [
      '--dart-define=FOO=a,b',
      '--android-project-arg=key=value',
      '--no-tree-shake-icons',
    ]);
  });
}

/// A file shaped like a contract v2 release-trust bundle (flutter build
/// verifies its signatures; the CLI checks only its shape).
String writeReleaseTrust() {
  final dir = Directory.systemTemp.createTempSync('release-trust');
  return (File(p.join(dir.path, 'release-trust.json'))..writeAsStringSync(
        jsonEncode({
          'schema': 'open-shorebird.release-trust',
          'contract_version': 2,
          'root_chain': <Object>[],
          'delegations': {'payload': '', 'signatures': <Object>[]},
        }),
      ))
      .path;
}

/// What a contract v2 (or, with [diversificationProfileId], v3) `flutter
/// build` writes for one build manifest.
void writeReleaseRecord(
  Directory directory,
  String toolchainId, {
  String? diversificationProfileId,
}) {
  directory.createSync(recursive: true);
  File(
    p.join(directory.path, 'build-manifest-${'a' * 64}.json'),
  ).writeAsStringSync(
    jsonEncode({
      'schema': 'open-shorebird.release-record',
      'contract_version': diversificationProfileId == null ? 2 : 3,
      'security_profile': diversificationProfileId == null
          ? 'hardened'
          : 'hardened-diversified',
      'diversification_profile_id': ?diversificationProfileId,
      'toolchain_id': toolchainId,
      'development_exceptions': false,
      'release_root_sha256': 'sha256:${'1' * 64}',
      'root_version': 1,
      'delegations_version': 1,
      'delegations_sha256': '2' * 64,
      'build_manifests': [
        {
          'manifest_sha256': 'a' * 64,
          'signer_key_id': 'sha256:${'3' * 64}',
          'config_sha256': '4' * 64,
          'modules': <Object>[],
        },
      ],
    }),
  );
}

/// A PKCS#8 PEM Ed25519 build-manifest signing key (hardening P3) in a temp
/// directory, and a platform whose environment names it.
String writeBuildManifestSigningKey() {
  final dir = Directory.systemTemp.createTempSync('manifest-key');
  final der = [
    0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, //
    0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
    ...List.filled(32, 7),
  ];
  return (File(p.join(dir.path, 'manifest.pem'))..writeAsStringSync(
        '-----BEGIN PRIVATE KEY-----\n${base64.encode(der)}\n'
        '-----END PRIVATE KEY-----\n',
      ))
      .path;
}

NativePlatform platformWithEnvironment(Map<String, String> environment) =>
    TestNativePlatform.from(
      NativePlatform.current!,
    ).copyWith(
      environment: {...NativePlatform.current!.environment, ...environment},
    );
