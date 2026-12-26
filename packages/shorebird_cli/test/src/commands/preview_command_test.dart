// cspell:words libinfo networkd FFFD
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io' hide Platform;
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/auth/auth.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/commands.dart';
import 'package:shorebird_cli/src/config/shorebird_yaml.dart';
import 'package:shorebird_cli/src/deployment_track.dart';
import 'package:shorebird_cli/src/executables/devicectl/apple_device.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';
import '../platform/apple/macho_fixture.dart' as macho_fixture;

/// The exit code of a mock process that exits after its output is delivered.
///
/// Dart doesn't guarantee that order for a real process, and preview doesn't
/// wait for the output: a child the app left running can hold the pipe open.
Future<int> exitAfterOutput() =>
    Future.delayed(Duration.zero, () => ExitCode.success.code);

void main() {
  useTempWorkingDirectory();
  group(PreviewCommand, () {
    const appId = 'test-app-id';
    const appDisplayName = 'Test App';
    const releaseVersion = '1.2.3';
    const track = DeploymentTrack.stable;
    const releaseId = 42;
    const androidArtifactId = 21;
    const iosArtifactId = 12;
    const macosArtifactId = 13;
    const stableTrackMismatch =
        'FormatException: This release uses the "stable" track. '
        'Set --track to that track, or choose a release configured '
        'for "staging".';

    String previewYaml({String? channel}) => channel == null
        ? 'app_id: $appId'
        : 'app_id: $appId\nchannel: $channel\n';

    late AppMetadata app;
    late AppleDevice appleDevice;
    late ArgResults argResults;
    late ArtifactManager artifactManager;
    late Auth auth;
    late Cache cache;
    late CodePushClientWrapper codePushClientWrapper;
    late ShorebirdLogger logger;
    late Directory previewDirectory;
    late TestNativePlatform platform;
    late Progress progress;
    late Release release;
    late ReleaseArtifact releaseArtifact;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdValidator shorebirdValidator;
    late PreviewCommand command;

    String previewEntryPath(ReleasePlatform platform, int artifactId) => p.join(
      previewDirectory.path,
      '${platform.name}_${releaseVersion}_$artifactId.preview',
    );

    String previewAppPath(
      ReleasePlatform platform,
      int artifactId, {
      String extension = '',
    }) {
      final entryPath = previewEntryPath(platform, artifactId);
      return p.join(
        entryPath,
        '${p.basenameWithoutExtension(entryPath)}$extension',
      );
    }

    String iosRunnerPath() =>
        previewAppPath(ReleasePlatform.ios, iosArtifactId, extension: '.app');

    String macosAppPath() => previewAppPath(
      ReleasePlatform.macos,
      macosArtifactId,
      extension: '.app',
    );

    const stubArchiveContents = 'zip';
    final stubArchiveHash = sha256
        .convert(utf8.encode(stubArchiveContents))
        .toString();

    Future<File> stagePreviewDownload(Invocation invocation) async =>
        File(invocation.namedArguments[#outputPath] as String)
          ..writeAsStringSync(stubArchiveContents);

    void stubPreviewDownload() {
      when(
        () => artifactManager.downloadPresignedArtifact(
          any(),
          expectedSize: any(named: 'expectedSize'),
          message: any(named: 'message'),
          outputPath: any(named: 'outputPath'),
        ),
      ).thenAnswer(stagePreviewDownload);
    }

    void writeApplePreviewApp(
      Directory appDirectory,
      List<String> yamlPath, {
      bool macos = false,
      bool includeYaml = true,
      String? channel,
    }) {
      final contents = macos ? ['Contents'] : <String>[];
      File(p.joinAll([appDirectory.path, ...contents, 'Info.plist']))
        ..createSync(recursive: true)
        ..writeAsStringSync('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict><key>CFBundleExecutable</key><string>Runner</string></dict>
</plist>
''');
      File(
          p.joinAll([
            appDirectory.path,
            ...contents,
            if (macos) 'MacOS',
            'Runner',
          ]),
        )
        ..createSync(recursive: true)
        ..writeAsBytesSync(macho_fixture.image());
      if (includeYaml) {
        File(p.joinAll([appDirectory.path, ...yamlPath]))
          ..createSync(recursive: true)
          ..writeAsStringSync(previewYaml(channel: channel), flush: true);
      }
    }

    String aabPath() {
      final platformName = ReleasePlatform.android.name;
      return p.join(
        previewDirectory.path,
        '${platformName}_${releaseVersion}_$androidArtifactId.preview.aab',
      );
    }

    String apksPath() {
      final platformName = ReleasePlatform.android.name;
      return p.join(
        previewDirectory.path,
        '${platformName}_${releaseVersion}_$androidArtifactId.preview.apks',
      );
    }

    const iosYamlPath = [
      'Frameworks',
      'App.framework',
      'flutter_assets',
      'shorebird.yaml',
    ];

    File setupIOSShorebirdYaml({
      bool includeYaml = true,
      String? channel,
    }) {
      when(
        () => artifactManager.extractZip(
          zipFile: any(named: 'zipFile'),
          outputDirectory: any(named: 'outputDirectory'),
        ),
      ).thenAnswer((invocation) async {
        writeApplePreviewApp(
          invocation.namedArguments[#outputDirectory] as Directory,
          iosYamlPath,
          includeYaml: includeYaml,
          channel: channel,
        );
      });
      return File(p.joinAll([iosRunnerPath(), ...iosYamlPath]));
    }

    Future<void> setupAndroidShorebirdYaml(Invocation invocation) async {
      File(
          p.join(
            (invocation.namedArguments[#outputDirectory] as Directory).path,
            'base',
            'assets',
            'flutter_assets',
            'shorebird.yaml',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('app_id: $appId', flush: true);
    }

    Future<File> createAabFile({
      required String? channel,
      String? yaml,
    }) async {
      final tempDir = Directory.systemTemp.createTempSync();
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final aabDirectory = Directory(p.join(tempDir.path, 'app-release'))
        ..createSync(recursive: true);
      final yamlContents = yaml ?? previewYaml(channel: channel);
      File(
          p.join(
            aabDirectory.path,
            'base',
            'assets',
            'flutter_assets',
            'shorebird.yaml',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync(yamlContents);

      // Include AndroidManifest.xml to match real AAB structure.
      File(
          p.join(
            aabDirectory.path,
            'base',
            'manifest',
            'AndroidManifest.xml',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('<manifest />');

      await ZipFileEncoder().zipDirectory(aabDirectory, filename: aabPath());

      final file = File(aabPath());
      when(() => releaseArtifact.size).thenReturn(file.lengthSync());
      when(
        () => releaseArtifact.hash,
      ).thenReturn(sha256.convert(file.readAsBytesSync()).toString());
      return file;
    }

    R runWithOverrides<R>(
      R Function() body, {
      LocalAbi processAbi = const TestDesktopAbi(),
    }) {
      return HttpOverrides.runZoned(
        () => runScoped(
          body,
          values: {
            abiRef.overrideWith(() => processAbi),
            artifactManagerRef.overrideWith(() => artifactManager),
            authRef.overrideWith(() => auth),
            cacheRef.overrideWith(() => cache),
            codePushClientWrapperRef.overrideWith(() => codePushClientWrapper),
            httpClientRef.overrideWith(() => httpClient),
            isJsonModeRef.overrideWith(() => false),
            loggerRef.overrideWith(() => logger),
            platformRef.overrideWith(() => platform),
            shorebirdEnvRef.overrideWith(() => shorebirdEnv),
            shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
          },
        ),
      );
    }

    setUpAll(() {
      registerFallbackValue(
        const AppleDevice(
          deviceProperties: DeviceProperties(name: 'iPhone 12'),
          hardwareProperties: HardwareProperties(
            platform: 'iOS',
            udid: '12345678-1234567890ABCDEF',
          ),
          connectionProperties: ConnectionProperties(
            transportType: 'wired',
            tunnelState: 'disconnected',
          ),
        ),
      );
      registerFallbackValue(Directory(''));
      registerFallbackValue(File(''));
      registerFallbackValue(MockHttpClient());
      registerFallbackValue(ReleasePlatform.android);
      registerFallbackValue(StreamController<List<int>>());
      registerFallbackValue(Uri());
    });

    setUp(() {
      app = MockAppMetadata();
      appleDevice = MockAppleDevice();
      argResults = MockArgResults();
      artifactManager = MockArtifactManager();
      auth = MockAuth();
      cache = MockCache();
      codePushClientWrapper = MockCodePushClientWrapper();
      logger = MockShorebirdLogger();
      platform = TestNativePlatform(
        operatingSystem: unsupportedOperatingSystem,
      );
      final previewsRoot = Directory.systemTemp.createTempSync();
      addTearDown(() => previewsRoot.deleteSync(recursive: true));
      previewDirectory = Directory(p.join(previewsRoot.path, appId))
        ..createSync();
      progress = MockProgress();
      release = MockRelease();
      releaseArtifact = MockReleaseArtifact();
      when(() => releaseArtifact.size).thenReturn(stubArchiveContents.length);
      when(() => releaseArtifact.hash).thenReturn(stubArchiveHash);
      shorebirdEnv = MockShorebirdEnv();
      shorebirdValidator = MockShorebirdValidator();
      command = PreviewCommand()
        ..testArgResults = argResults
        ..testRunner = usageRunner();

      when(() => argResults.wasParsed('app-id')).thenReturn(true);
      when(() => argResults['app-id']).thenReturn(appId);
      when(() => argResults['release-version']).thenReturn(releaseVersion);
      when(() => argResults['staging']).thenReturn(false);
      when(
        () => argResults['track'],
      ).thenReturn(DeploymentTrack.stable.channel);
      when(() => argResults.wasParsed(any())).thenReturn(true);
      when(() => argResults.wasParsed('staging')).thenReturn(false);
      when(() => auth.isAuthenticated).thenReturn(true);
      when(() => cache.getPreviewDirectory(any())).thenReturn(previewDirectory);
      when(
        () => codePushClientWrapper.getApps(),
      ).thenAnswer((_) async => [app]);
      when(
        () => codePushClientWrapper.getReleases(
          appId: any(named: 'appId'),
          sideloadableOnly: any(named: 'sideloadableOnly'),
        ),
      ).thenAnswer((_) async => [release]);
      when(
        () => codePushClientWrapper.getReleaseArtifact(
          appId: any(named: 'appId'),
          releaseId: any(named: 'releaseId'),
          arch: any(named: 'arch'),
          platform: any(named: 'platform'),
        ),
      ).thenAnswer((_) async => releaseArtifact);
      when(() => app.appId).thenReturn(appId);
      when(() => app.displayName).thenReturn(appDisplayName);
      when(() => release.id).thenReturn(releaseId);
      when(() => release.version).thenReturn(releaseVersion);
      when(() => release.createdAt).thenReturn(DateTime(2023));
      when(() => release.platforms).thenReturn({
        ReleasePlatform.android: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.ios: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.linux: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.macos: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.windows: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
      });
      when(() => logger.progress(any())).thenReturn(progress);
      when(() => progress.fail(any())).thenReturn(null);
      when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(null);
      stubValidatePreconditions(shorebirdValidator, signInOnly: true);
    });

    test('accepts --channel as an alias of --track', () {
      final results = command.argParser.parse(['--channel', 'beta']);
      expect(results['track'], equals('beta'));
    });

    group('when --staging is passed', () {
      setUp(() {
        when(() => argResults.wasParsed('staging')).thenReturn(true);
      });

      test('throws a usage exception naming --track=staging', () async {
        await expectLater(
          runWithOverrides(command.run),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              'The --staging flag has been removed. '
                  'Use --track=staging instead.',
            ),
          ),
        );
      });
    });

    group('when validation fails', () {
      final exception = ValidationFailedException();
      setUp(() {
        stubValidatePreconditions(
          shorebirdValidator,
          signInOnly: true,
          throws: exception,
        );
      });

      test('exits with exit code from validation error', () async {
        await expectLater(
          runWithOverrides(command.run),
          completion(equals(exception.exitCode.code)),
        );
        verify(
          () => shorebirdValidator.validatePreconditions(
            checkUserIsAuthenticated: true,
          ),
        ).called(1);
      });
    });

    group('when querying for releases fails', () {
      final exception = Exception('oops');

      setUp(() {
        when(
          () => codePushClientWrapper.getReleases(
            appId: any(named: 'appId'),
            sideloadableOnly: any(named: 'sideloadableOnly'),
          ),
        ).thenThrow(exception);
      });

      test('exits with code 70', () async {
        await expectLater(
          () => runWithOverrides(command.run),
          throwsA(exception),
        );
        verify(() => codePushClientWrapper.getReleases(appId: appId)).called(1);
      });
    });

    group('when no releases exist', () {
      setUp(() {
        when(
          () => codePushClientWrapper.getReleases(
            appId: any(named: 'appId'),
            sideloadableOnly: any(named: 'sideloadableOnly'),
          ),
        ).thenAnswer((_) async => []);
      });

      test('prints error and exits with usage code', () async {
        final result = await runWithOverrides(command.run);
        expect(result, ExitCode.usage.code);
        verify(
          () => logger.err('No previewable releases found for app $appId.'),
        ).called(1);
        verify(
          () => logger.info(
            '''Create one with ${lightCyan.wrap('shorebird release <platform>')}, or pass --app-id=<app-id> to preview a different app.''',
          ),
        ).called(1);
      });
    });

    group('when no releases are found for the specified release', () {
      setUp(() {
        when(
          () => codePushClientWrapper.getReleases(
            appId: any(named: 'appId'),
            sideloadableOnly: any(named: 'sideloadableOnly'),
          ),
        ).thenAnswer((_) async => [release]);
        when(
          () => argResults['release-version'],
        ).thenReturn('not-a-real-version');
      });

      test('prints error and exits with usage code', () async {
        final result = await runWithOverrides(command.run);
        expect(result, ExitCode.usage.code);
        verify(
          () => logger.err(
            'No previewable release found for version not-a-real-version.',
          ),
        ).called(1);
        verify(
          () => logger.info(
            '''Previewable versions: $releaseVersion. Pass one with --release-version=<version> or omit it to choose interactively.''',
          ),
        ).called(1);
      });
    });

    group('when release is not supported on the current OS', () {
      setUp(() {
        platform = platform.copyWith(operatingSystem: NativePlatform.windows);

        when(
          () => release.platforms,
        ).thenReturn({
          ReleasePlatform.ios: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });
      });

      test('prints error message and exits with usage code', () async {
        final result = await runWithOverrides(command.run);
        expect(result, ExitCode.usage.code);
        verify(
          () => logger.err(
            '''Release $releaseVersion only has iOS artifacts, which cannot be previewed from windows.''',
          ),
        ).called(1);
        verify(
          () => logger.info(
            '''Platforms previewable from this machine: Android, Windows. iOS releases can only be previewed from macOS.''',
          ),
        ).called(1);
      });

      test('refuses a macOS release from Windows', () async {
        // A desktop preview launches the release's own executable, so macOS
        // is no more previewable from Windows than iOS is. It used to be
        // offered here: the supported list excluded iOS and nothing else.
        when(
          () => release.platforms,
        ).thenReturn({
          ReleasePlatform.macos: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });

        final result = await runWithOverrides(command.run);

        expect(result, ExitCode.usage.code);
        verify(
          () => logger.err(
            '''Release $releaseVersion only has macOS artifacts, which cannot be previewed from windows.''',
          ),
        ).called(1);
      });
    });

    group('android', () {
      const releasePlatform = ReleasePlatform.android;
      const releaseArtifactUrl = 'https://example.com/release.aab';
      const packageName = 'com.example.app';
      const logTimestamp = '10-24 12:56:32.517';

      late Adb adb;
      late Bundletool bundletool;
      late Process process;

      R runWithOverrides<R>(
        R Function() body, {
        LocalAbi processAbi = const TestDesktopAbi(),
      }) {
        return HttpOverrides.runZoned(
          () => runScoped(
            body,
            values: {
              abiRef.overrideWith(() => processAbi),
              adbRef.overrideWith(() => adb),
              isJsonModeRef.overrideWith(() => false),
              artifactManagerRef.overrideWith(() => artifactManager),
              authRef.overrideWith(() => auth),
              bundletoolRef.overrideWith(() => bundletool),
              cacheRef.overrideWith(() => cache),
              codePushClientWrapperRef.overrideWith(
                () => codePushClientWrapper,
              ),
              httpClientRef.overrideWith(() => httpClient),
              loggerRef.overrideWith(() => logger),
              platformRef.overrideWith(() => platform),
              shorebirdEnvRef.overrideWith(() => shorebirdEnv),
              shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
            },
          ),
        );
      }

      setUp(() {
        adb = MockAdb();
        bundletool = MockBundleTool();
        process = MockProcess();

        when(() => releaseArtifact.id).thenReturn(androidArtifactId);
        when(() => argResults['platform']).thenReturn(releasePlatform.name);
        stubPreviewDownload();
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => bundletool.getPackageName(any()),
        ).thenAnswer((_) async => packageName);
        when(
          () => bundletool.buildApks(
            bundle: any(named: 'bundle'),
            output: any(named: 'output'),
            keystore: any(named: 'keystore'),
            keystorePassword: any(named: 'keystorePassword'),
            keyPassword: any(named: 'keyPassword'),
            keyAlias: any(named: 'keyAlias'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => bundletool.installApks(
            apks: any(named: 'apks'),
            deviceId: any(named: 'deviceId'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => adb.uninstallApp(
            package: any(named: 'package'),
            deviceId: any(named: 'deviceId'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => adb.startApp(
            package: any(named: 'package'),
            deviceId: any(named: 'deviceId'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => adb.latestLogTimestamp(deviceId: any(named: 'deviceId')),
        ).thenAnswer((_) async => logTimestamp);
        when(
          () => adb.logcat(
            filter: any(named: 'filter'),
            deviceId: any(named: 'deviceId'),
            since: any(named: 'since'),
          ),
        ).thenAnswer((_) async => process);
        when(
          () => process.exitCode,
        ).thenAnswer((_) => exitAfterOutput());
        when(() => process.stdout).thenAnswer((_) => const Stream.empty());
        when(() => process.stderr).thenAnswer((_) => const Stream.empty());
        when(() => releaseArtifact.url).thenReturn(releaseArtifactUrl);
        when(() => releaseArtifact.arch).thenReturn('app');
        when(() => release.platforms).thenReturn({
          ReleasePlatform.android: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.ios: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });
      });

      // This should probably be outside of the android group, but because
      // we want to verify that android-specific behavior is used, here it is.
      group(
        'when release has a mix of supported and unsupported platforms',
        () {
          setUp(() {
            platform = platform.copyWith(
              operatingSystem: NativePlatform.windows,
            );

            when(
              () => artifactManager.extractZip(
                zipFile: any(named: 'zipFile'),
                outputDirectory: any(named: 'outputDirectory'),
              ),
            ).thenAnswer(setupAndroidShorebirdYaml);

            when(() => release.platforms).thenReturn({
              ReleasePlatform.ios: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
              ReleasePlatform.android: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
            });
          });

          test('outputs apks path', () async {
            await runWithOverrides(command.run);
            final apksLink = link(uri: Uri.parse(apksPath()));
            verify(
              () => progress.complete('Built apks: ${cyan.wrap(apksLink)}'),
            ).called(1);
          });

          test('does not prompt for platform, uses android', () async {
            await runWithOverrides(command.run);

            verify(() => bundletool.installApks(apks: apksPath())).called(1);
            verifyNever(
              () => logger.chooseOne<String>(
                any(),
                choices: any(named: 'choices'),
                display: any(named: 'display'),
              ),
            );
          });

          group('when valid keystore is specified', () {
            const keystore = 'keystore.jks';
            const keystorePassword = 'pass:keystorePassword';
            const keyPassword = 'pass:keyPassword';
            const keyAlias = 'keyAlias';

            setUp(() {
              when(() => argResults['ks']).thenReturn(keystore);
              when(() => argResults['ks-pass']).thenReturn(keystorePassword);
              when(() => argResults['ks-key-pass']).thenReturn(keyPassword);
              when(() => argResults['ks-key-alias']).thenReturn(keyAlias);
            });

            test('builds apks with keystore', () async {
              await runWithOverrides(command.run);

              verify(
                () => bundletool.buildApks(
                  bundle: aabPath(),
                  output: apksPath(),
                  keystore: keystore,
                  keystorePassword: keystorePassword,
                  keyPassword: keyPassword,
                  keyAlias: keyAlias,
                ),
              ).called(1);
            });
          });

          group('when keystorePassword is missing', () {
            const keystore = 'keystore.jks';

            setUp(() {
              when(() => argResults['ks']).thenReturn(keystore);
            });

            test('exits with usage error', () async {
              await expectLater(
                runWithOverrides(command.run),
                throwsA(
                  isA<UsageException>().having(
                    (e) => e.message,
                    'message',
                    '''--ks requires --ks-pass (e.g. --ks-pass=pass:<password> or --ks-pass=file:<path>).''',
                  ),
                ),
              );

              // Keystore arguments are checked before anything is fetched.
              verifyNever(
                () => codePushClientWrapper.getReleases(
                  appId: any(named: 'appId'),
                  sideloadableOnly: any(named: 'sideloadableOnly'),
                ),
              );
              verifyNever(
                () => codePushClientWrapper.getReleaseArtifact(
                  appId: any(named: 'appId'),
                  releaseId: any(named: 'releaseId'),
                  arch: any(named: 'arch'),
                  platform: any(named: 'platform'),
                ),
              );
              verifyNever(
                () => bundletool.buildApks(
                  bundle: aabPath(),
                  output: apksPath(),
                  keystore: any(named: 'keystore'),
                  keystorePassword: any(named: 'keystorePassword'),
                  keyPassword: any(named: 'keyPassword'),
                  keyAlias: any(named: 'keyAlias'),
                ),
              );
            });
          });

          group('when keyAlias is missing', () {
            const keystore = 'keystore.jks';
            const keystorePassword = 'keystorePassword';

            setUp(() {
              when(() => argResults['ks']).thenReturn(keystore);
              when(() => argResults['ks-pass']).thenReturn(keystorePassword);
            });

            test('exits with usage error', () async {
              await expectLater(
                runWithOverrides(command.run),
                throwsA(
                  isA<UsageException>().having(
                    (e) => e.message,
                    'message',
                    '--ks requires --ks-key-alias=<alias>.',
                  ),
                ),
              );

              verifyNever(
                () => bundletool.buildApks(
                  bundle: aabPath(),
                  output: apksPath(),
                  keystore: any(named: 'keystore'),
                  keystorePassword: any(named: 'keystorePassword'),
                  keyPassword: any(named: 'keyPassword'),
                  keyAlias: any(named: 'keyAlias'),
                ),
              );
            });
          });

          group('when keystorePassword is invalid', () {
            const keystore = 'keystore.jks';
            const keystorePassword = 'keystorePassword';
            const keyPassword = 'pass:keyPassword';
            const keyAlias = 'keyAlias';

            setUp(() {
              when(() => argResults['ks']).thenReturn(keystore);
              when(() => argResults['ks-pass']).thenReturn(keystorePassword);
              when(() => argResults['ks-key-pass']).thenReturn(keyPassword);
              when(() => argResults['ks-key-alias']).thenReturn(keyAlias);
            });

            test('exits with usage error', () async {
              await expectLater(
                runWithOverrides(command.run),
                throwsA(
                  isA<UsageException>().having(
                    (e) => e.message,
                    'message',
                    '''--ks-pass must start with "pass:" or "file:" (e.g. --ks-pass=pass:<password> or --ks-pass=file:<path>).''',
                  ),
                ),
              );

              verifyNever(
                () => bundletool.buildApks(
                  bundle: aabPath(),
                  output: apksPath(),
                  keystore: any(named: 'keystore'),
                  keystorePassword: any(named: 'keystorePassword'),
                  keyPassword: any(named: 'keyPassword'),
                  keyAlias: any(named: 'keyAlias'),
                ),
              );
            });
          });

          group('when keyPassword is invalid', () {
            const keystore = 'keystore.jks';
            const keystorePassword = 'file:keystorePasswordFile';
            const keyPassword = 'keyPassword';
            const keyAlias = 'keyAlias';

            setUp(() {
              when(() => argResults['ks']).thenReturn(keystore);
              when(() => argResults['ks-pass']).thenReturn(keystorePassword);
              when(() => argResults['ks-key-pass']).thenReturn(keyPassword);
              when(() => argResults['ks-key-alias']).thenReturn(keyAlias);
            });

            test('exits with usage error', () async {
              await expectLater(
                runWithOverrides(command.run),
                throwsA(
                  isA<UsageException>().having(
                    (e) => e.message,
                    'message',
                    '''--ks-key-pass must start with "pass:" or "file:" (e.g. --ks-key-pass=pass:<password> or --ks-key-pass=file:<path>).''',
                  ),
                ),
              );

              verifyNever(
                () => bundletool.buildApks(
                  bundle: aabPath(),
                  output: apksPath(),
                  keystore: any(named: 'keystore'),
                  keystorePassword: any(named: 'keystorePassword'),
                  keyPassword: any(named: 'keyPassword'),
                  keyAlias: any(named: 'keyAlias'),
                ),
              );
            });
          });
        },
      );

      group('bundled track', () {
        setUp(() {
          artifactManager = ArtifactManager();
        });

        final matching = [
          (
            'omitted channel',
            track.channel,
            'app_id: $appId\n# channel: staging\n',
          ),
          (
            'plain custom channel',
            'team-preview',
            previewYaml(channel: 'team-preview'),
          ),
          (
            'spaced channel with CRLF line endings',
            DeploymentTrack.staging.channel,
            '  app_id: $appId\r\n  channel  :   staging   \r\n',
          ),
        ];
        for (final (label, channel, yaml) in matching) {
          test('preserves the AAB for a matching $label', () async {
            final aab = await createAabFile(channel: null, yaml: yaml);
            final original = aab.readAsBytesSync();
            when(() => argResults['track']).thenReturn(channel);

            expect(await runWithOverrides(command.run), ExitCode.success.code);

            expect(aab.readAsBytesSync(), original);
            verify(
              () => bundletool.buildApks(bundle: aab.path, output: apksPath()),
            ).called(1);
          });
        }

        test('rejects a different track before building APKs', () async {
          final aab = await createAabFile(channel: null);
          final original = aab.readAsBytesSync();
          final cachedApks = File(apksPath())..writeAsStringSync('previous');
          when(
            () => argResults['track'],
          ).thenReturn(DeploymentTrack.staging.channel);

          expect(await runWithOverrides(command.run), ExitCode.software.code);

          expect(aab.readAsBytesSync(), original);
          expect(cachedApks.readAsStringSync(), 'previous');
          verify(() => progress.fail(stableTrackMismatch)).called(1);
          verifyNever(() => bundletool.getPackageName(any()));
          verifyNever(() => bundletool.installApks(apks: any(named: 'apks')));
        });

        final ambiguous = [
          ('inline comment', 'staging', 'channel: staging # team preview'),
          ('explicit null', 'stable', 'channel: null'),
          ('quoted channel', 'staging', 'channel: "staging"'),
          ('multiline channel', 'staging', 'channel: >-\n  staging'),
          (
            'duplicate channel',
            'staging',
            'channel: staging\nchannel: staging',
          ),
          ('nested channel', 'stable', 'other:\n  channel: staging'),
          ('quoted key', 'staging', '"channel": staging'),
          ('U+0085 channel suffix', 'staging\u0085', 'channel: staging\u0085'),
          ('U+00A0 channel suffix', 'staging\u00A0', 'channel: staging\u00A0'),
          ('channel containing a sequence', 'stable', 'channel: [broken]'),
        ];
        for (final (label, requested, field) in ambiguous) {
          test('rejects a bundled $label before building APKs', () async {
            final aab = await createAabFile(
              channel: null,
              yaml: 'app_id: $appId\n$field\n',
            );
            final original = aab.readAsBytesSync();
            final cachedApks = File(apksPath())..writeAsStringSync('previous');
            when(() => argResults['track']).thenReturn(requested);

            expect(await runWithOverrides(command.run), ExitCode.software.code);

            expect(aab.readAsBytesSync(), original);
            expect(cachedApks.readAsStringSync(), 'previous');
            verify(
              () => progress.fail(
                any(
                  that: contains(
                    'Rebuild the release with one unquoted '
                    'top-level channel value',
                  ),
                ),
              ),
            ).called(1);
            verifyNever(() => bundletool.getPackageName(any()));
            verifyNever(() => bundletool.installApks(apks: any(named: 'apks')));
          });
        }

        test(
          'rejects a BOM-prefixed channel the updater does not see',
          () async {
            final aab = await createAabFile(
              channel: null,
              yaml: '\uFEFFchannel: staging\napp_id: $appId\n',
            );
            final original = aab.readAsBytesSync();
            when(
              () => argResults['track'],
            ).thenReturn(DeploymentTrack.staging.channel);

            expect(await runWithOverrides(command.run), ExitCode.software.code);

            expect(aab.readAsBytesSync(), original);
            verifyNever(() => bundletool.getPackageName(any()));
            verifyNever(() => bundletool.installApks(apks: any(named: 'apks')));
          },
        );
      });

      group('when querying for release artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: 'aab',
              platform: releasePlatform,
            ),
          ).called(1);
        });
      });

      group('when downloading release artifact fails', () {
        final exception = Exception('oops');
        setUp(() {
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: any(named: 'expectedSize'),
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenThrow(exception);
        });

        test('logs the failure and throws ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          final arch = releaseArtifact.arch;
          verify(
            () => logger.err(
              'Failed to download the $arch artifact: $exception',
            ),
          ).called(1);
          verify(
            () => logger.info('Re-run the command to try the download again.'),
          ).called(1);
          // The partial .aab must not be mistaken for a cached download.
          expect(File(aabPath()).existsSync(), isFalse);
          expect(previewDirectory.listSync(), isEmpty);
        });

        test('preserves an AAB cached by another download', () async {
          const artifactBytes = [1, 2, 3];
          when(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: artifactBytes.length,
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenAnswer((invocation) async {
            final staged = File(
              invocation.namedArguments[#outputPath] as String,
            );
            expect(staged.existsSync(), isFalse);
            File(aabPath()).writeAsBytesSync(artifactBytes);
            throw exception;
          });

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );

          expect(File(aabPath()).readAsBytesSync(), artifactBytes);
        });
      });

      test(
        'replaces a zero-byte cached aab instead of treating it as a cache hit',
        () async {
          File(aabPath()).createSync(recursive: true);
          const freshContents = 'fresh-aab';
          final freshHash = sha256
              .convert(utf8.encode(freshContents))
              .toString();
          when(() => releaseArtifact.size).thenReturn(freshContents.length);
          when(() => releaseArtifact.hash).thenReturn(freshHash);
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: freshContents.length,
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenAnswer((invocation) async {
            final outputPath = invocation.namedArguments[#outputPath] as String;
            return File(outputPath)..writeAsStringSync(freshContents);
          });

          final result = await runWithOverrides(command.run);

          expect(result, equals(ExitCode.success.code));
          expect(File(aabPath()).readAsStringSync(), equals(freshContents));
          verify(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: freshContents.length,
              message: 'Downloading app',
              outputPath: any(named: 'outputPath'),
            ),
          ).called(1);
        },
      );

      test('reuses a non-empty cached aab without downloading', () async {
        final aab = await createAabFile(channel: null);
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);

        final result = await runWithOverrides(command.run);

        expect(result, equals(ExitCode.success.code));
        verifyNever(
          () => artifactManager.downloadPresignedArtifact(
            any(),
            expectedSize: aab.lengthSync(),
            message: any(named: 'message'),
            outputPath: any(named: 'outputPath'),
          ),
        );
      });

      test(
        'redownloads a cached aab whose digest does not match metadata',
        () async {
          File(aabPath())
            ..createSync(recursive: true)
            ..writeAsStringSync('bad');
          stubPreviewDownload();
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          final result = await runWithOverrides(command.run);

          expect(result, equals(ExitCode.success.code));
          expect(File(aabPath()).readAsStringSync(), stubArchiveContents);
          verify(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: stubArchiveContents.length,
              message: 'Downloading app',
              outputPath: any(named: 'outputPath'),
            ),
          ).called(1);
        },
      );

      test(
        'rejects an Android aab download whose SHA-256 mismatches metadata',
        () async {
          when(() => releaseArtifact.hash).thenReturn('0' * 64);
          stubPreviewDownload();

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );

          expect(File(aabPath()).existsSync(), isFalse);
          expect(previewDirectory.listSync(), isEmpty);
          verifyNever(() => bundletool.buildApks(
                bundle: any(named: 'bundle'),
                output: any(named: 'output'),
              ));
        },
      );

      group('when unable to find shorebird.yaml', () {
        test('exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(
            () => progress.fail('Exception: Unable to find shorebird.yaml'),
          ).called(1);
        });
      });

      test(
        'downloads a fresh AAB when only the older preview cache exists',
        () async {
          final oldAab = File(aabPath().replaceFirst('.preview.aab', '.aab'))
            ..writeAsStringSync('older preview');
          stubPreviewDownload();
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          expect(await runWithOverrides(command.run), ExitCode.success.code);

          expect(File(aabPath()).readAsStringSync(), 'zip');
          expect(oldAab.readAsStringSync(), 'older preview');
          verify(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: 3,
              message: 'Downloading app',
              outputPath: any(
                named: 'outputPath',
                that: startsWith(previewDirectory.path),
              ),
            ),
          ).called(1);
        },
      );

      group('when extracting metadata fails', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);
        });

        test('exits with code 70', () async {
          final exception = Exception('oops');
          when(() => bundletool.getPackageName(any())).thenThrow(exception);
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(() => bundletool.getPackageName(aabPath())).called(1);
        });
      });

      group('when building apks fails', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          final exception = Exception('oops');
          when(
            () => bundletool.buildApks(
              bundle: any(named: 'bundle'),
              output: any(named: 'output'),
            ),
          ).thenThrow(exception);
        });

        test('exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(
            () => bundletool.buildApks(bundle: aabPath(), output: apksPath()),
          ).called(1);
        });
      });

      group('when installing apks fails', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          final exception = Exception('oops');
          when(
            () => bundletool.installApks(apks: any(named: 'apks')),
          ).thenThrow(exception);
        });

        test('exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(() => bundletool.installApks(apks: apksPath())).called(1);
        });
      });

      group('when uninstalling the app fails', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          final exception = Exception('oops');
          when(
            () => adb.uninstallApp(package: any(named: 'package')),
          ).thenThrow(exception);
        });

        test('exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(() => adb.uninstallApp(package: packageName)).called(1);
          verifyNever(
            () => bundletool.installApks(apks: any(named: 'apks')),
          );
        });
      });

      group('when starting app fails', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          final exception = Exception('oops');
          when(
            () => adb.startApp(package: any(named: 'package')),
          ).thenThrow(exception);
        });

        test('exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(() => adb.startApp(package: packageName)).called(1);
        });
      });

      group('when logcat process fails', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          when(() => process.exitCode).thenAnswer((_) async => 1);
        });

        test('exits with non-zero exit code', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(1));
          verify(
            () => adb.logcat(filter: 'flutter', since: logTimestamp),
          ).called(1);
        });
      });

      test('reads the device log from just before the app starts', () async {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);

        await runWithOverrides(command.run);

        verifyInOrder([
          () => adb.uninstallApp(package: packageName),
          () => bundletool.installApks(apks: apksPath()),
          () => adb.latestLogTimestamp(),
          () => adb.startApp(package: packageName),
          () => adb.logcat(filter: 'flutter', since: logTimestamp),
        ]);
      });

      test('pipes stdout output to logger', () async {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);

        final completer = Completer<int>();
        when(() => process.exitCode).thenAnswer((_) => completer.future);
        const output = 'hello world';
        when(
          () => process.stdout,
        ).thenAnswer((_) => Stream.value(utf8.encode(output)));
        final result = runWithOverrides(command.run);
        completer.complete(0);
        await expectLater(await result, equals(ExitCode.success.code));
        verify(() => logger.info(output)).called(1);
      });

      test('pipes stderr output to logger', () async {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);

        final completer = Completer<int>();
        when(() => process.exitCode).thenAnswer((_) => completer.future);
        const output = 'hello world';
        when(
          () => process.stderr,
        ).thenAnswer((_) => Stream.value(utf8.encode(output)));
        final result = runWithOverrides(command.run);
        completer.complete(0);
        await expectLater(await result, equals(ExitCode.success.code));
        verify(() => logger.err(output)).called(1);
      });

      test('logs whole lines when a character spans two chunks', () async {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);
        final bytes = utf8.encode('caf\u00e9\nnext\n');
        when(() => process.stdout).thenAnswer(
          (_) => Stream.fromIterable([bytes.sublist(0, 4), bytes.sublist(4)]),
        );
        when(() => process.stderr).thenAnswer(
          (_) => Stream.fromIterable([bytes.sublist(0, 4), bytes.sublist(4)]),
        );

        final result = await runWithOverrides(command.run);
        expect(result, equals(ExitCode.success.code));
        verify(() => logger.info('caf\u00e9')).called(1);
        verify(() => logger.info('next')).called(1);
        verify(() => logger.err('caf\u00e9')).called(1);
        verify(() => logger.err('next')).called(1);
      });

      test('handles non-UTF8 bytes in output without throwing', () async {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);

        final completer = Completer<int>();
        when(() => process.exitCode).thenAnswer((_) => completer.future);
        // Create byte sequences with invalid UTF-8: 0xFF is not valid in UTF-8
        // "Hello" + 0xFF + "!" for stdout, "Error" + 0xFF + "!" for stderr
        when(
          () => process.stdout,
        ).thenAnswer(
          (_) => Stream.value([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0xFF, 0x21]),
        );
        when(
          () => process.stderr,
        ).thenAnswer(
          (_) => Stream.value([0x45, 0x72, 0x72, 0x6F, 0x72, 0xFF, 0x21]),
        );
        final result = runWithOverrides(command.run);
        completer.complete(0);
        await expectLater(await result, equals(ExitCode.success.code));
        // The invalid bytes should be replaced with the replacement character
        verify(() => logger.info('Hello\uFFFD!')).called(1);
        verify(() => logger.err('Error\uFFFD!')).called(1);
      });

      group('when in a shorebird project without flavors', () {
        setUp(() {
          when(
            () => shorebirdEnv.getShorebirdYaml(),
          ).thenReturn(const ShorebirdYaml(appId: 'test-app-id'));
          when(() => argResults.wasParsed('app-id')).thenReturn(false);
          when(() => argResults['app-id']).thenReturn(null);
        });

        test('does not prompt or query for app', () async {
          await runWithOverrides(command.run);

          verifyNever(
            () => logger.chooseOne<AppMetadata>(
              'Which app would you like to preview?',
              choices: any(named: 'choices'),
              display: any(named: 'display'),
              hint: any(named: 'hint'),
            ),
          );
          verifyNever(() => codePushClientWrapper.getApps());
        });

        group('when --flavor is passed', () {
          setUp(() {
            when(() => argResults['flavor']).thenReturn('prod');
          });

          test('exits with a usage error before fetching', () async {
            final exitCode = await runWithOverrides(command.run);

            expect(exitCode, equals(ExitCode.usage.code));
            verify(
              () => logger.err(
                '''The project does not have any flavors defined (no "flavors" in shorebird.yaml), but --flavor was provided. Re-run without --flavor, or run "shorebird init" to detect flavors.''',
              ),
            ).called(1);
            verifyNever(
              () => codePushClientWrapper.getReleases(
                appId: any(named: 'appId'),
                sideloadableOnly: any(named: 'sideloadableOnly'),
              ),
            );
          });
        });
      });

      group('when in shorebird project with flavors', () {
        setUp(() {
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
            const ShorebirdYaml(
              appId: 'test-app-id',
              flavors: {'dev': 'dev-app-id', 'prod': 'prod-app-id'},
            ),
          );
          when(() => argResults.wasParsed('app-id')).thenReturn(false);
          when(() => argResults['app-id']).thenReturn(null);
          when(
            () => logger.chooseOne<String>(
              any(),
              choices: any(named: 'choices'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn('dev');
        });

        test('prompts for the flavor', () async {
          await runWithOverrides(command.run);

          verify(
            () => logger.chooseOne<String>(
              'Which app flavor?',
              choices: ['dev', 'prod'],
              hint:
                  'Pass --flavor=<flavor> to preview a specific flavor '
                  'without prompting.',
            ),
          ).called(1);
          verify(
            () => codePushClientWrapper.getReleases(appId: 'dev-app-id'),
          ).called(1);
        });

        group('when --flavor is passed', () {
          setUp(() {
            when(() => argResults['flavor']).thenReturn('prod');
          });

          test('uses that flavor without prompting', () async {
            await runWithOverrides(command.run);

            verifyNever(
              () => logger.chooseOne<String>(
                any(),
                choices: any(named: 'choices'),
                hint: any(named: 'hint'),
              ),
            );
            verify(
              () => codePushClientWrapper.getReleases(appId: 'prod-app-id'),
            ).called(1);
          });
        });

        group('when --flavor is not defined in shorebird.yaml', () {
          setUp(() {
            when(() => argResults['flavor']).thenReturn('missing');
          });

          test('exits with a usage error before fetching', () async {
            final exitCode = await runWithOverrides(command.run);

            expect(exitCode, equals(ExitCode.usage.code));
            verify(
              () => logger.err(
                'This project does not have a flavor named "missing". Pass '
                'one of: dev, prod (from "flavors" in shorebird.yaml).',
              ),
            ).called(1);
            verifyNever(
              () => codePushClientWrapper.getReleases(
                appId: any(named: 'appId'),
                sideloadableOnly: any(named: 'sideloadableOnly'),
              ),
            );
          });
        });

        group('when --app-id is also passed', () {
          setUp(() {
            when(() => argResults['flavor']).thenReturn('missing');
            when(() => argResults['app-id']).thenReturn('explicit-app-id');
          });

          test('uses --app-id and ignores --flavor', () async {
            await runWithOverrides(command.run);

            verify(
              () => codePushClientWrapper.getReleases(appId: 'explicit-app-id'),
            ).called(1);
          });
        });
      });

      group('when --flavor is passed outside a shorebird project', () {
        setUp(() {
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(null);
          when(() => argResults['app-id']).thenReturn(null);
          when(() => argResults['flavor']).thenReturn('prod');
        });

        test('exits with a usage error without prompting', () async {
          final exitCode = await runWithOverrides(command.run);

          expect(exitCode, equals(ExitCode.usage.code));
          verify(
            () => logger.err(
              '--flavor needs a shorebird.yaml to read the app ID from. Run '
              'this from your Shorebird project, or pass --app-id instead.',
            ),
          ).called(1);
          verifyNever(() => codePushClientWrapper.getApps());
        });
      });

      group('when app-id is not specified', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          when(() => argResults.wasParsed('app-id')).thenReturn(false);
          when(() => argResults['app-id']).thenReturn(null);
          when(
            () => logger.chooseOne<AppMetadata>(
              any(),
              choices: any(named: 'choices'),
              display: any(named: 'display'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn(app);
        });

        test('queries for apps', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          final captured =
              verify(
                    () => logger.chooseOne<AppMetadata>(
                      any(),
                      choices: any(named: 'choices'),
                      display: captureAny(named: 'display'),
                      hint: any(named: 'hint'),
                    ),
                  ).captured.single
                  as String Function(AppMetadata);
          expect(captured(app), equals(app.displayName));
          verify(() => codePushClientWrapper.getApps()).called(1);
        });

        test('shows the app id of apps that share a display name', () async {
          final twin = MockAppMetadata();
          final other = MockAppMetadata();
          when(() => twin.appId).thenReturn('twin-app-id');
          when(() => twin.displayName).thenReturn(app.displayName);
          when(() => other.appId).thenReturn('other-app-id');
          when(() => other.displayName).thenReturn('Other App');
          when(
            () => codePushClientWrapper.getApps(),
          ).thenAnswer((_) async => [app, twin, other]);

          await runWithOverrides(command.run);

          final display =
              verify(
                    () => logger.chooseOne<AppMetadata>(
                      any(),
                      choices: any(named: 'choices'),
                      display: captureAny(named: 'display'),
                      hint: any(named: 'hint'),
                    ),
                  ).captured.single
                  as String Function(AppMetadata);
          expect(display(app), equals('${app.displayName} ($appId)'));
          expect(display(twin), equals('${app.displayName} (twin-app-id)'));
          expect(display(other), equals('Other App'));
        });
      });

      group('when release-version is not specified', () {
        late Release otherRelease;

        setUp(() {
          otherRelease = MockRelease();
          when(() => otherRelease.appId).thenReturn(appId);
          when(() => otherRelease.version).thenReturn(releaseVersion);
          when(() => otherRelease.createdAt).thenReturn(DateTime(2023));
          when(() => otherRelease.displayName).thenReturn('2.0.0+1');
          when(() => otherRelease.platforms).thenReturn({
            ReleasePlatform.macos: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
            ReleasePlatform.windows: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
          });
          when(() => argResults['release-version']).thenReturn(null);
          when(() => argResults['platform']).thenReturn(releasePlatform.name);
          when(
            () => logger.chooseOne<Release>(
              any(),
              choices: any(named: 'choices'),
              display: any(named: 'display'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn(release);
          when(
            () => codePushClientWrapper.getReleases(
              appId: any(named: 'appId'),
              sideloadableOnly: any(named: 'sideloadableOnly'),
            ),
          ).thenAnswer((_) async => [release, otherRelease]);
        });

        test('only uses releases that '
            'support the current platform', () async {
          await runWithOverrides(command.run);
          // Only one release matches the platform, so chooseRelease
          // auto-selects it without prompting.
          verifyNever(
            () => logger.chooseOne<Release>(
              any(),
              choices: any(named: 'choices'),
              display: any(named: 'display'),
              hint: any(named: 'hint'),
            ),
          );
        });
      });

      group('when platform is not specified', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);
          // We only prompt when there are multiple platforms to choose from
          platform = platform.copyWith(operatingSystem: NativePlatform.macOS);

          when(() => argResults['platform']).thenReturn(null);
          when(
            () => logger.chooseOne<String>(
              any(),
              choices: any(named: 'choices'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn(releasePlatform.displayName);
        });

        test('prompts for platforms', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          final platforms =
              verify(
                    () => logger.chooseOne<String>(
                      any(),
                      choices: captureAny(named: 'choices'),
                      hint: any(named: 'hint'),
                    ),
                  ).captured.single
                  as List<String>;
          expect(
            platforms,
            equals([
              ReleasePlatform.android.displayName,
              ReleasePlatform.ios.displayName,
            ]),
          );
        });
      });

      group('when no apps are found', () {
        setUp(() {
          when(() => argResults.wasParsed('app-id')).thenReturn(false);
          when(() => argResults['app-id']).thenReturn(null);
          when(
            () => codePushClientWrapper.getApps(),
          ).thenAnswer((_) async => []);
        });

        test('exits early with success code', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          verifyNever(
            () => logger.chooseOne<AppMetadata>(
              any(),
              choices: any(named: 'choices'),
              display: captureAny(named: 'display'),
              hint: any(named: 'hint'),
            ),
          );
          verify(() => codePushClientWrapper.getApps()).called(1);
          verify(() => logger.info('No apps found')).called(1);
        });
      });

      group('when no releases are found', () {
        setUp(() {
          when(() => argResults['release-version']).thenReturn(null);
          when(
            () => codePushClientWrapper.getReleases(
              appId: any(named: 'appId'),
              sideloadableOnly: any(named: 'sideloadableOnly'),
            ),
          ).thenAnswer((_) async => []);
        });

        test('logs error message exits early', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.usage.code));
          verifyNever(
            () => logger.chooseOne<AppMetadata>(
              any(),
              choices: any(named: 'choices'),
              display: captureAny(named: 'display'),
              hint: any(named: 'hint'),
            ),
          );
          verify(
            () => codePushClientWrapper.getReleases(
              appId: appId,
              sideloadableOnly: true,
            ),
          ).called(1);
          verify(
            () => logger.err(
              'No previewable Android releases found for app $appId.',
            ),
          ).called(1);
        });
      });

      group('when release-version is not specified', () {
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          when(() => argResults['release-version']).thenReturn(null);
          when(
            () => logger.chooseOne<Release>(
              any(),
              choices: any(named: 'choices'),
              display: any(named: 'display'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn(release);

          // Need 2+ releases so chooseRelease prompts instead of
          // auto-selecting.
          final otherRelease = MockRelease();
          when(() => otherRelease.id).thenReturn(999);
          when(() => otherRelease.version).thenReturn('0.0.1');
          when(() => otherRelease.createdAt).thenReturn(DateTime(2022));
          when(() => otherRelease.platforms).thenReturn({
            ReleasePlatform.android: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
          });
          when(
            () => codePushClientWrapper.getReleases(
              appId: any(named: 'appId'),
              sideloadableOnly: any(named: 'sideloadableOnly'),
            ),
          ).thenAnswer((_) async => [release, otherRelease]);
        });

        test('queries for releases', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          final captured =
              verify(
                    () => logger.chooseOne<Release>(
                      any(),
                      choices: any(named: 'choices'),
                      display: captureAny(named: 'display'),
                      hint: any(named: 'hint'),
                    ),
                  ).captured.single
                  as String Function(Release);
          expect(captured(release), equals('$releaseVersion  (Jan 1)'));
          verify(
            () => codePushClientWrapper.getReleases(
              appId: appId,
              sideloadableOnly: true,
            ),
          ).called(1);
        });
      });

      test('forwards deviceId to adb and bundletool', () async {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer(setupAndroidShorebirdYaml);

        const deviceId = '1234';
        when(() => argResults['device-id']).thenReturn(deviceId);
        await runWithOverrides(command.run);

        verify(
          () => bundletool.installApks(
            apks: any(named: 'apks'),
            deviceId: deviceId,
          ),
        ).called(1);
        verify(
          () => adb.startApp(
            package: any(named: 'package'),
            deviceId: deviceId,
          ),
        ).called(1);
        verify(() => adb.latestLogTimestamp(deviceId: deviceId)).called(1);
        verify(
          () => adb.logcat(
            filter: any(named: 'filter'),
            deviceId: deviceId,
            since: logTimestamp,
          ),
        ).called(1);
      });

      group('when fetching the artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
        });
      });
    });

    group('ios', () {
      const releaseArtifactUrl = 'https://example.com/runner.app';
      const releasePlatform = ReleasePlatform.ios;
      late Devicectl devicectl;
      late IOSDeploy iosDeploy;

      R runWithOverrides<R>(
        R Function() body, {
        LocalAbi processAbi = const TestDesktopAbi(),
      }) {
        return HttpOverrides.runZoned(
          () => runScoped(
            body,
            values: {
              abiRef.overrideWith(() => processAbi),
              adbRef.overrideWith(() => adb),
              artifactManagerRef.overrideWith(() => artifactManager),
              authRef.overrideWith(() => auth),
              bundletoolRef.overrideWith(() => bundletool),
              cacheRef.overrideWith(() => cache),
              codePushClientWrapperRef.overrideWith(
                () => codePushClientWrapper,
              ),
              devicectlRef.overrideWith(() => devicectl),
              httpClientRef.overrideWith(() => httpClient),
              iosDeployRef.overrideWith(() => iosDeploy),
              loggerRef.overrideWith(() => logger),
              platformRef.overrideWith(() => platform),
              shorebirdEnvRef.overrideWith(() => shorebirdEnv),
              shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
            },
          ),
        );
      }

      setUp(() {
        devicectl = MockDevicectl();
        iosDeploy = MockIOSDeploy();

        when(() => releaseArtifact.id).thenReturn(iosArtifactId);
        when(() => appleDevice.name).thenReturn('iPhone 12');
        when(() => appleDevice.udid).thenReturn('12345678-1234567890ABCDEF');
        when(() => argResults['platform']).thenReturn(releasePlatform.name);
        stubPreviewDownload();
        setupIOSShorebirdYaml();

        when(
          () => devicectl.deviceForLaunch(deviceId: any(named: 'deviceId')),
        ).thenAnswer((_) async => null);
        when(
          () => devicectl.listAllIosDevices(),
        ).thenAnswer((_) async => []);
        when(
          () => devicectl.installAndLaunchApp(
            runnerAppDirectory: any(named: 'runnerAppDirectory'),
            device: any(named: 'device'),
          ),
        ).thenAnswer((_) async => ExitCode.success.code);
        when(() => iosDeploy.installIfNeeded()).thenAnswer((_) async {});
        when(
          () => iosDeploy.installAndLaunchApp(
            bundlePath: any(named: 'bundlePath'),
            deviceId: any(named: 'deviceId'),
          ),
        ).thenAnswer((_) async => ExitCode.success.code);
        when(() => release.platforms).thenReturn({
          ReleasePlatform.android: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.ios: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });
        when(() => releaseArtifact.url).thenReturn(releaseArtifactUrl);
        when(() => releaseArtifact.arch).thenReturn('app');
        platform = platform.copyWith(operatingSystem: NativePlatform.macOS);
      });

      test('ensures ios-deploy is installed', () async {
        await runWithOverrides(command.run);
        verify(() => iosDeploy.installIfNeeded()).called(1);
      });

      group('when querying for release artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: 'runner',
              platform: releasePlatform,
            ),
          ).called(1);
        });
      });

      group('when downloading release artifact fails', () {
        final exception = Exception('oops');
        setUp(() {
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: any(named: 'expectedSize'),
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenThrow(exception);
        });

        test('logs the failure and throws ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          final arch = releaseArtifact.arch;
          verify(
            () => logger.err(
              'Failed to download the $arch artifact: $exception',
            ),
          ).called(1);
          verify(
            () => logger.info('Re-run the command to try the download again.'),
          ).called(1);
        });
      });

      group('when extracting release artifact fails', () {
        final exception = Exception('oops');
        setUp(() {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenThrow(exception);
        });

        test('logs the failure and throws ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          final arch = releaseArtifact.arch;
          verify(
            () => logger.err(
              'Failed to download the $arch artifact: $exception',
            ),
          ).called(1);
          verify(
            () => logger.info('Re-run the command to try the download again.'),
          ).called(1);
        });
      });

      test('refuses to publish an iOS app without shorebird.yaml', () async {
        setupIOSShorebirdYaml(includeYaml: false);

        await expectLater(
          runWithOverrides(command.run),
          throwsA(isA<ProcessExit>()),
        );
        expect(previewDirectory.listSync(), isEmpty);
        verifyNever(
          () => iosDeploy.installAndLaunchApp(
            bundlePath: any(named: 'bundlePath'),
            deviceId: any(named: 'deviceId'),
          ),
        );
      });

      group('when device-id arg is provided', () {
        const devicectlDeviceId = '12345';
        setUp(() {
          when(() => appleDevice.udid).thenReturn(devicectlDeviceId);
          when(
            () => devicectl.listAvailableIosDevices(),
          ).thenAnswer((_) async => [appleDevice]);
        });

        test('uses matching devicectl device if found', () async {
          when(
            () => argResults['device-id'],
          ).thenAnswer((_) => devicectlDeviceId);

          setupIOSShorebirdYaml();
          await runWithOverrides(command.run);

          verifyNever(
            () => iosDeploy.installAndLaunchApp(bundlePath: iosRunnerPath()),
          );
        });

        group('when no devicectl devices have matching id', () {
          setUp(() {
            when(
              () => argResults['device-id'],
            ).thenAnswer((_) => 'not-a-device-id');
            setupIOSShorebirdYaml();
          });

          test('falls back to ios-deploy', () async {
            await runWithOverrides(command.run);

            verify(
              () => progress.complete(
                '''No iOS 17+ device found, looking for devices running iOS 16 or lower''',
              ),
            ).called(1);
            verify(
              () => logger.info(PreviewCommand.iosSimulatorNotSupportedMessage),
            ).called(1);
            verify(
              () => iosDeploy.installAndLaunchApp(
                bundlePath: iosRunnerPath(),
                deviceId: 'not-a-device-id',
              ),
            ).called(1);
          });
        });
      });

      group('when devicectl returns a usable device', () {
        setUp(() {
          when(
            () => devicectl.deviceForLaunch(deviceId: any(named: 'deviceId')),
          ).thenAnswer((_) async => appleDevice);
          setupIOSShorebirdYaml();
        });

        test('uses devicectl', () async {
          await runWithOverrides(command.run);
          verify(
            () => devicectl.installAndLaunchApp(
              runnerAppDirectory: any(named: 'runnerAppDirectory'),
              device: any(named: 'device'),
            ),
          ).called(1);
          verifyNever(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          );
          verifyNever(
            () => logger.info(PreviewCommand.iosSimulatorNotSupportedMessage),
          );
        });
      });

      group('when devicectl knows of an unreachable iOS 17+ device', () {
        late AppleDevice unreachableDevice;

        setUp(() {
          unreachableDevice = MockAppleDevice();
          when(() => unreachableDevice.name).thenReturn('Locked iPhone');
          when(
            () => unreachableDevice.udid,
          ).thenReturn('UNREACHABLE-UDID');
          when(() => unreachableDevice.isAvailable).thenReturn(false);
          when(
            () => unreachableDevice.osVersion,
          ).thenReturn(Version(17, 4, 1));
          when(
            () => unreachableDevice.osVersionString,
          ).thenReturn('17.4.1');
          when(
            () => devicectl.listAllIosDevices(),
          ).thenAnswer((_) async => [unreachableDevice]);
          // The device never comes back, so the wait exhausts its attempts.
          when(
            () => devicectl.listAvailableIosDevices(),
          ).thenAnswer((_) async => []);
          command.deviceWaitDelayFactor = Duration.zero;
          setupIOSShorebirdYaml();
        });

        test('does not attempt ios-deploy and exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verifyNever(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          );
        });

        test('says what it is waiting for, then that it gave up', () async {
          await runWithOverrides(command.run);
          verify(
            () => logger.progress(
              any(
                that: stringContainsInOrder([
                  'Waiting for',
                  'Locked iPhone',
                  '17.4.1',
                  'reachable',
                ]),
              ),
            ),
          ).called(1);
          verify(
            () => progress.fail(
              any(
                that: stringContainsInOrder([
                  'Locked iPhone',
                  '17.4.1',
                  'did not become reachable',
                ]),
              ),
            ),
          ).called(1);
        });

        test(
          'tells the user to plug in or unlock and that ios-deploy was skipped',
          () async {
            await runWithOverrides(command.run);
            verify(
              () => logger.info(
                any(
                  that: stringContainsInOrder([
                    'Unlock the device',
                    'connect it via USB',
                    'continue on its own',
                    'ios-deploy',
                    'iOS 17',
                  ]),
                ),
              ),
            ).called(1);
          },
        );

        group('when the device becomes reachable while waiting', () {
          setUp(() {
            final reachable = MockAppleDevice();
            when(() => reachable.name).thenReturn('Locked iPhone');
            when(() => reachable.udid).thenReturn('UNREACHABLE-UDID');
            when(() => reachable.isAvailable).thenReturn(true);
            when(() => devicectl.listAvailableIosDevices()).thenAnswer(
              (_) async => [reachable],
            );
          });

          test('installs on it instead of giving up', () async {
            final result = await runWithOverrides(command.run);
            expect(result, equals(ExitCode.success.code));
            verify(
              () => devicectl.installAndLaunchApp(
                runnerAppDirectory: any(named: 'runnerAppDirectory'),
                device: any(named: 'device'),
              ),
            ).called(1);
            verifyNever(() => progress.fail(any()));
          });
        });

        group('when --device-id matches the unreachable device', () {
          setUp(() {
            // The existing --device-id branch in installAndLaunchIos calls
            // listAvailableIosDevices(); the unreachable device is filtered
            // out of that list, so it returns empty.
            when(
              () => devicectl.listAvailableIosDevices(),
            ).thenAnswer((_) async => []);
            when(
              () => argResults['device-id'],
            ).thenAnswer((_) => 'UNREACHABLE-UDID');
          });

          test('still emits the hint and skips ios-deploy', () async {
            final result = await runWithOverrides(command.run);
            expect(result, equals(ExitCode.software.code));
            verifyNever(
              () => iosDeploy.installAndLaunchApp(
                bundlePath: any(named: 'bundlePath'),
                deviceId: any(named: 'deviceId'),
              ),
            );
          });
        });

        group('when --device-id does not match any known device', () {
          setUp(() {
            when(
              () => devicectl.listAvailableIosDevices(),
            ).thenAnswer((_) async => []);
            when(
              () => argResults['device-id'],
            ).thenAnswer((_) => 'SOME-OTHER-UDID');
          });

          test('falls back to ios-deploy (no hint)', () async {
            await runWithOverrides(command.run);
            verify(
              () => iosDeploy.installAndLaunchApp(
                bundlePath: any(named: 'bundlePath'),
                deviceId: 'SOME-OTHER-UDID',
              ),
            ).called(1);
          });
        });
      });

      group('when devicectl knows of an unreachable iOS 16 device', () {
        late AppleDevice oldUnreachableDevice;

        setUp(() {
          oldUnreachableDevice = MockAppleDevice();
          when(() => oldUnreachableDevice.name).thenReturn('Old iPhone');
          when(() => oldUnreachableDevice.udid).thenReturn('OLD-UDID');
          when(() => oldUnreachableDevice.isAvailable).thenReturn(false);
          when(
            () => oldUnreachableDevice.osVersion,
          ).thenReturn(Version(16, 7, 0));
          when(
            () => oldUnreachableDevice.osVersionString,
          ).thenReturn('16.7.0');
          when(
            () => devicectl.listAllIosDevices(),
          ).thenAnswer((_) async => [oldUnreachableDevice]);
          setupIOSShorebirdYaml();
        });

        test('falls back to ios-deploy (the hint is iOS 17+ only)', () async {
          await runWithOverrides(command.run);
          verify(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).called(1);
          verify(
            () => logger.info(PreviewCommand.iosSimulatorNotSupportedMessage),
          ).called(1);
        });
      });

      group('when listAllIosDevices throws', () {
        setUp(() {
          when(
            () => devicectl.listAllIosDevices(),
          ).thenThrow(Exception('devicectl exploded'));
          setupIOSShorebirdYaml();
        });

        test('silently falls through to ios-deploy', () async {
          await runWithOverrides(command.run);
          verify(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).called(1);
        });
      });

      group('when install/launch throws', () {
        setUp(() {
          setupIOSShorebirdYaml();
          final exception = Exception('oops');
          when(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenThrow(exception);
        });

        test('exits with code 70', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.software.code));
          verify(
            () => iosDeploy.installAndLaunchApp(bundlePath: iosRunnerPath()),
          ).called(1);
        });
      });

      group('when install/launch succeeds (production)', () {
        late File shorebirdYaml;
        setUp(() {
          shorebirdYaml = setupIOSShorebirdYaml();
          when(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('exits with code 0', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          verify(
            () => iosDeploy.installAndLaunchApp(bundlePath: iosRunnerPath()),
          ).called(1);
          expect(shorebirdYaml.readAsStringSync(), equals('app_id: $appId'));
        });
      });

      group('when the iOS release uses staging', () {
        late File shorebirdYaml;
        setUp(() {
          when(
            () => argResults['track'],
          ).thenReturn(DeploymentTrack.staging.channel);
          shorebirdYaml = setupIOSShorebirdYaml(
            channel: DeploymentTrack.staging.channel,
          );
          when(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('installs and preserves the bundled config', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          verify(
            () => iosDeploy.installAndLaunchApp(bundlePath: iosRunnerPath()),
          ).called(1);
          expect(
            shorebirdYaml.readAsBytesSync(),
            utf8.encode(previewYaml(channel: DeploymentTrack.staging.channel)),
          );
        });
      });

      test(
        'rejects a different track without changing the iOS bundle',
        () async {
          final shorebirdYaml = setupIOSShorebirdYaml();
          when(
            () => argResults['track'],
          ).thenReturn(DeploymentTrack.staging.channel);

          expect(await runWithOverrides(command.run), ExitCode.software.code);

          expect(shorebirdYaml.readAsBytesSync(), utf8.encode(previewYaml()));
          verify(() => progress.fail(stableTrackMismatch)).called(1);
          verifyNever(() => iosDeploy.installIfNeeded());
          verifyNever(
            () => devicectl.installAndLaunchApp(
              runnerAppDirectory: any(named: 'runnerAppDirectory'),
              device: any(named: 'device'),
            ),
          );
          verifyNever(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          );
        },
      );

      group('when fetching the artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
        });
      });

      group('when the android release is not sideloadable', () {
        setUp(() {
          final releaseWithAllPlatforms = MockRelease();
          when(() => releaseWithAllPlatforms.id).thenReturn(releaseId);
          when(
            () => releaseWithAllPlatforms.version,
          ).thenReturn(releaseVersion);
          when(() => releaseWithAllPlatforms.platforms).thenReturn({
            ReleasePlatform.ios: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
            ReleasePlatform.android: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
          });
          when(
            () => release.platforms,
          ).thenReturn({
            ReleasePlatform.ios: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
          });
          when(
            () => codePushClientWrapper.getReleases(
              appId: any(named: 'appId'),
              sideloadableOnly: true,
            ),
          ).thenAnswer((_) async => [release]);
          when(
            () => codePushClientWrapper.getReleases(appId: any(named: 'appId')),
          ).thenAnswer((_) async => [releaseWithAllPlatforms]);
        });

        test('does not warn since the user explicitly asked for iOS', () async {
          final exitCode = await runWithOverrides(command.run);
          expect(exitCode, equals(ExitCode.success.code));

          verifyNever(
            () => logger.warn(
              '''The ${ReleasePlatform.android.displayName} artifact for this release is not previewable.''',
            ),
          );
        });
      });

      group('when the ios release is not sideloadable', () {
        setUp(() {
          final releaseWithAllPlatforms = MockRelease();
          when(() => releaseWithAllPlatforms.id).thenReturn(releaseId);
          when(
            () => releaseWithAllPlatforms.version,
          ).thenReturn(releaseVersion);
          when(() => releaseWithAllPlatforms.platforms).thenReturn({
            ReleasePlatform.ios: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
            ReleasePlatform.android: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
          });
          when(
            () => release.platforms,
          ).thenReturn({
            ReleasePlatform.android: const ReleasePlatformDetails(
              status: ReleaseStatus.active,
            ),
          });
          when(
            () => codePushClientWrapper.getReleases(
              appId: any(named: 'appId'),
              sideloadableOnly: true,
            ),
          ).thenAnswer((_) async => [release]);
          when(
            () => codePushClientWrapper.getReleases(appId: any(named: 'appId')),
          ).thenAnswer((_) async => [releaseWithAllPlatforms]);
        });

        test(
          'prints error that platform is not previewable and exits',
          () async {
            await expectLater(
              runWithOverrides(command.run),
              completion(equals(ExitCode.usage.code)),
            );

            verify(
              () => logger.err(
                'No previewable iOS releases found for app $appId.',
              ),
            ).called(1);
          },
        );
      });
    });

    group('linux', () {
      const executableName = 'my_app';
      const releaseArtifactUrl = 'https://example.com/Release.zip';
      const releaseArtifactId = 42;

      String entryPath() =>
          previewEntryPath(ReleasePlatform.linux, releaseArtifactId);

      String executablePath() => p.join(
        previewAppPath(ReleasePlatform.linux, releaseArtifactId),
        executableName,
      );

      late ReleaseArtifact linuxReleaseArtifact;
      late ShorebirdProcess shorebirdProcess;
      late Process process;

      void setupPreviewArtifact(
        Directory baseDirectory, {
        bool includeExecutable = true,
        String? channel,
      }) {
        File(p.join(baseDirectory.path, 'lib', 'libapp.so'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(desktopElfHeader());
        File(
            p.join(
              baseDirectory.path,
              'data',
              'flutter_assets',
              'shorebird.yaml',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync(previewYaml(channel: channel), flush: true);
        if (includeExecutable) {
          File(p.join(baseDirectory.path, executableName))
            ..createSync(recursive: true)
            ..writeAsBytesSync(desktopElfHeader());
        }
      }

      R runWithOverrides<R>(
        R Function() body, {
        LocalAbi processAbi = const TestDesktopAbi(),
      }) {
        return HttpOverrides.runZoned(
          () => runScoped(
            body,
            values: {
              abiRef.overrideWith(() => processAbi),
              artifactManagerRef.overrideWith(() => artifactManager),
              authRef.overrideWith(() => auth),
              cacheRef.overrideWith(() => cache),
              codePushClientWrapperRef.overrideWith(
                () => codePushClientWrapper,
              ),
              httpClientRef.overrideWith(() => httpClient),
              loggerRef.overrideWith(() => logger),
              platformRef.overrideWith(() => platform),
              processRef.overrideWith(() => shorebirdProcess),
              shorebirdEnvRef.overrideWith(() => shorebirdEnv),
              shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
            },
          ),
        );
      }

      setUp(() {
        shorebirdProcess = MockShorebirdProcess();
        process = MockProcess();
        linuxReleaseArtifact = MockReleaseArtifact();
        when(() => linuxReleaseArtifact.size).thenReturn(3);
        when(() => linuxReleaseArtifact.hash).thenReturn(stubArchiveHash);

        platform = platform.copyWith(operatingSystem: NativePlatform.linux);

        stubPreviewDownload();
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer((invocation) async {
          setupPreviewArtifact(
            invocation.namedArguments[#outputDirectory] as Directory,
          );
        });

        when(
          () => process.stdout,
        ).thenAnswer((_) => Stream.value(utf8.encode('hello world')));
        when(
          () => process.stderr,
        ).thenAnswer((_) => Stream.value(utf8.encode('hello error')));
        when(
          () => process.exitCode,
        ).thenAnswer((_) => exitAfterOutput());

        when(
          () => shorebirdProcess.start(any(), any()),
        ).thenAnswer((_) async => process);
        when(() => shorebirdProcess.run(any(), any())).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout: null,
            stderr: null,
          ),
        );

        when(() => linuxReleaseArtifact.id).thenReturn(releaseArtifactId);
        when(() => linuxReleaseArtifact.url).thenReturn(releaseArtifactUrl);
        when(() => linuxReleaseArtifact.arch).thenReturn('app');

        when(
          () => release.platforms,
        ).thenReturn({
          ReleasePlatform.linux: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });

        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: any(named: 'platform'),
          ),
        ).thenAnswer((_) async => linuxReleaseArtifact);
      });

      test('selects the native ARM64 archive for preview', () async {
        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: any(named: 'platform'),
          ),
        ).thenThrow(ProcessExit(ExitCode.software.code));
        await expectLater(
          () => runWithOverrides(
            command.run,
            processAbi: const TestDesktopAbi(Abi.linuxArm64),
          ),
          throwsA(isA<ProcessExit>()),
        );
        verify(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: appId,
            releaseId: releaseId,
            arch: 'bundle_aarch64',
            platform: ReleasePlatform.linux,
          ),
        ).called(1);
      });

      group('when getting release artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: primaryLinuxReleaseArtifactArch,
              platform: ReleasePlatform.linux,
            ),
          ).called(1);
        });
      });

      test(
        'a failed download leaves no staged archive or ready entry',
        () async {
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: any(named: 'expectedSize'),
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenAnswer((invocation) async {
            await stagePreviewDownload(invocation);
            throw Exception('oops');
          });

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: 3,
              message: 'Downloading app',
              outputPath: any(
                named: 'outputPath',
                that: startsWith(previewDirectory.path),
              ),
            ),
          ).called(1);
          verify(
            () => logger.err(
              'Failed to download the app artifact: Exception: oops',
            ),
          ).called(1);
          expect(previewDirectory.listSync(), isEmpty);
          verifyNever(() => shorebirdProcess.start(any(), any()));
        },
      );

      test(
        'retries an interrupted extraction and reuses the ready entry',
        () async {
          var extractionCount = 0;
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer((invocation) async {
            final archive = invocation.namedArguments[#zipFile] as File;
            final output =
                invocation.namedArguments[#outputDirectory] as Directory;
            expect(archive.existsSync(), isTrue);
            expect(Directory(entryPath()).existsSync(), isFalse);
            setupPreviewArtifact(output);
            if (extractionCount++ == 0) throw Exception('interrupted');
          });

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          expect(previewDirectory.listSync(), isEmpty);
          verifyNever(() => shorebirdProcess.start(any(), any()));

          expect(await runWithOverrides(command.run), ExitCode.success.code);
          expect(await runWithOverrides(command.run), ExitCode.success.code);

          expect(extractionCount, 2);
          expect(previewDirectory.listSync().map((entity) => entity.path), [
            entryPath(),
          ]);
          verify(() => shorebirdProcess.start(executablePath(), [])).called(2);
          verify(() => logger.info('hello world')).called(2);
          verify(() => logger.err('hello error')).called(2);
        },
      );

      test(
        'rejects an archive without the Linux executable before publishing',
        () async {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer((invocation) async {
            final output =
                invocation.namedArguments[#outputDirectory] as Directory;
            setupPreviewArtifact(output, includeExecutable: false);
          });

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          expect(previewDirectory.listSync(), isEmpty);
          verifyNever(() => shorebirdProcess.start(any(), any()));
        },
      );

      test(
        'rejects a different track and reuses the original Linux bundle',
        () async {
          final channel = DeploymentTrack.staging.channel;
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer((invocation) async {
            final output =
                invocation.namedArguments[#outputDirectory] as Directory;
            setupPreviewArtifact(output, channel: channel);
          });

          expect(await runWithOverrides(command.run), ExitCode.software.code);
          verifyNever(() => shorebirdProcess.run('chmod', any()));
          verifyNever(() => shorebirdProcess.start(any(), any()));

          final yaml = File(
            p.join(
              previewAppPath(ReleasePlatform.linux, releaseArtifactId),
              'data',
              'flutter_assets',
              'shorebird.yaml',
            ),
          );
          final original = utf8.encode(previewYaml(channel: channel));
          expect(yaml.readAsBytesSync(), original);

          when(() => argResults['track']).thenReturn(channel);
          expect(await runWithOverrides(command.run), ExitCode.success.code);
          expect(yaml.readAsBytesSync(), original);
          verify(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).called(1);
          verify(() => shorebirdProcess.start(executablePath(), [])).called(1);
        },
      );

      final damagedFiles = {
        'an empty AOT library': (path: ['lib', 'libapp.so'], contents: ''),
        'a malformed config': (
          path: ['data', 'flutter_assets', 'shorebird.yaml'],
          contents: 'app_id: [',
        ),
        'a config without a mapping': (
          path: ['data', 'flutter_assets', 'shorebird.yaml'],
          contents: '- $appId',
        ),
        'an ambiguous channel': (
          path: ['data', 'flutter_assets', 'shorebird.yaml'],
          contents: 'app_id: $appId\nchannel: stable # note\n',
        ),
      };
      for (final MapEntry(key: label, value: damage) in damagedFiles.entries) {
        test('refuses to publish an extraction with $label', () async {
          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer((invocation) async {
            final output =
                invocation.namedArguments[#outputDirectory] as Directory;
            setupPreviewArtifact(output);
            File(p.joinAll([output.path, ...damage.path])).writeAsStringSync(
              damage.contents,
            );
          });

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          expect(previewDirectory.listSync(), isEmpty);
          verifyNever(() => shorebirdProcess.start(any(), any()));
        });

        test('redownloads a published extraction with $label', () async {
          expect(await runWithOverrides(command.run), ExitCode.success.code);
          final appPath = previewAppPath(
            ReleasePlatform.linux,
            releaseArtifactId,
          );
          File(p.joinAll([appPath, ...damage.path])).writeAsStringSync(
            damage.contents,
          );

          expect(await runWithOverrides(command.run), ExitCode.success.code);

          verify(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).called(2);
          verify(() => shorebirdProcess.start(executablePath(), [])).called(2);
        });
      }

      test(
        'replaces an incomplete entry and rejects readiness for another hash',
        () async {
          final entry = Directory(entryPath())..createSync();
          final partial = File(p.join(entry.path, 'partial'))..createSync();
          expect(await runWithOverrides(command.run), ExitCode.success.code);
          expect(partial.existsSync(), isFalse);

          const secondPayload = 'z22';
          final secondHash = sha256
              .convert(utf8.encode(secondPayload))
              .toString();
          when(() => linuxReleaseArtifact.hash).thenReturn(secondHash);
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: any(named: 'expectedSize'),
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenAnswer(
            (invocation) async =>
                File(invocation.namedArguments[#outputPath] as String)
                  ..writeAsStringSync(secondPayload),
          );
          expect(await runWithOverrides(command.run), ExitCode.success.code);

          verify(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: 3,
              message: 'Downloading app',
              outputPath: any(named: 'outputPath'),
            ),
          ).called(2);
          verify(() => cache.markPreviewUsed(entry.path)).called(2);
        },
      );

      test(
        'rejects a downloaded preview archive whose SHA-256 mismatches '
        'without extracting or caching',
        () async {
          when(() => linuxReleaseArtifact.hash).thenReturn('f' * 64);

          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );

          verifyNever(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          );
          verifyNever(() => shorebirdProcess.start(any(), any()));
          expect(previewDirectory.listSync(recursive: true), isEmpty);
        },
      );

      test(
        'rejects path traversal in release version when building artifact path',
        () {
          when(() => release.version).thenReturn('../../evil');
          expect(
            () => runWithOverrides(
              () => command.getArtifactPath(
                appId: appId,
                release: release,
                artifact: linuxReleaseArtifact,
                platform: ReleasePlatform.linux,
              ),
            ),
            throwsA(isA<FormatException>()),
          );
        },
      );

      for (final fail in [false, true]) {
        test(
          'preserves the winner when a peer ${fail ? 'fails' : 'finishes'}',
          () async {
            final firstExtractionStarted = Completer<void>();
            final finishFirstExtraction = Completer<void>();
            var extractions = 0;
            when(
              () => artifactManager.extractZip(
                zipFile: any(named: 'zipFile'),
                outputDirectory: any(named: 'outputDirectory'),
              ),
            ).thenAnswer((invocation) async {
              final output =
                  invocation.namedArguments[#outputDirectory] as Directory;
              final first = extractions++ == 0;
              setupPreviewArtifact(output);
              if (first) {
                firstExtractionStarted.complete();
                await finishFirstExtraction.future;
                if (fail) throw Exception('interrupted');
              }
              File(
                p.join(output.path, 'publisher'),
              ).writeAsStringSync(first ? 'first' : 'second');
            });

            final first = runWithOverrides(command.run);
            final firstResult = expectLater(
              first,
              fail
                  ? throwsA(isA<ProcessExit>())
                  : completion(ExitCode.success.code),
            );
            await firstExtractionStarted.future;
            try {
              expect(Directory(entryPath()).existsSync(), isFalse);
              expect(
                await runWithOverrides(command.run),
                ExitCode.success.code,
              );
            } finally {
              finishFirstExtraction.complete();
            }
            await firstResult;

            final app = File(executablePath()).parent;
            expect(
              File(p.join(app.path, 'publisher')).readAsStringSync(),
              'second',
            );
            expect(previewDirectory.listSync().map((entity) => entity.path), [
              entryPath(),
            ]);
            verify(
              () => shorebirdProcess.start(executablePath(), []),
            ).called(fail ? 1 : 2);
          },
        );
      }

      test('logs whole lines when a character spans two chunks', () async {
        final bytes = utf8.encode('caf\u00e9\nnext\n');
        when(() => process.stdout).thenAnswer(
          (_) => Stream.fromIterable([bytes.sublist(0, 4), bytes.sublist(4)]),
        );
        when(() => process.stderr).thenAnswer(
          (_) => Stream.fromIterable([bytes.sublist(0, 4), bytes.sublist(4)]),
        );

        final result = await runWithOverrides(command.run);
        expect(result, equals(ExitCode.success.code));
        verify(() => logger.info('caf\u00e9')).called(1);
        verify(() => logger.info('next')).called(1);
        verify(() => logger.err('caf\u00e9')).called(1);
        verify(() => logger.err('next')).called(1);
      });

      test('handles non-UTF8 bytes in output without throwing', () async {
        // Create byte sequences with invalid UTF-8: 0xFF is not valid in UTF-8
        // "Hello" + 0xFF + "!" for stdout, "Error" + 0xFF + "!" for stderr
        when(
          () => process.stdout,
        ).thenAnswer(
          (_) => Stream.value([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0xFF, 0x21]),
        );
        when(
          () => process.stderr,
        ).thenAnswer(
          (_) => Stream.value([0x45, 0x72, 0x72, 0x6F, 0x72, 0xFF, 0x21]),
        );

        final result = await runWithOverrides(command.run);
        expect(result, equals(ExitCode.success.code));
        // The invalid bytes should be replaced with the replacement character
        verify(() => logger.info('Hello\uFFFD!')).called(1);
        verify(() => logger.err('Error\uFFFD!')).called(1);
      });
    });

    group('macos', () {
      const releaseArtifactUrl = 'https://example.com/sample.app';
      const releasePlatform = ReleasePlatform.macos;

      late Ditto ditto;
      late Open open;

      R runWithOverrides<R>(
        R Function() body, {
        LocalAbi processAbi = const TestDesktopAbi(),
      }) {
        return HttpOverrides.runZoned(
          () => runScoped(
            body,
            values: {
              abiRef.overrideWith(() => processAbi),
              adbRef.overrideWith(() => adb),
              artifactManagerRef.overrideWith(() => artifactManager),
              authRef.overrideWith(() => auth),
              bundletoolRef.overrideWith(() => bundletool),
              cacheRef.overrideWith(() => cache),
              codePushClientWrapperRef.overrideWith(
                () => codePushClientWrapper,
              ),
              dittoRef.overrideWith(() => ditto),
              httpClientRef.overrideWith(() => httpClient),
              loggerRef.overrideWith(() => logger),
              platformRef.overrideWith(() => platform),
              openRef.overrideWith(() => open),
              shorebirdEnvRef.overrideWith(() => shorebirdEnv),
              shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
            },
          ),
        );
      }

      const macosYamlPath = [
        'Contents',
        'Frameworks',
        'App.framework',
        'Resources',
        'flutter_assets',
        'shorebird.yaml',
      ];

      File setupMacosShorebirdYaml({
        bool includeYaml = true,
        String? channel,
      }) {
        when(
          () => ditto.extract(
            source: any(named: 'source'),
            destination: any(named: 'destination'),
          ),
        ).thenAnswer((invocation) async {
          writeApplePreviewApp(
            Directory(invocation.namedArguments[#destination] as String),
            macosYamlPath,
            macos: true,
            includeYaml: includeYaml,
            channel: channel,
          );
        });
        return File(p.joinAll([macosAppPath(), ...macosYamlPath]));
      }

      setUp(() {
        ditto = MockDitto();
        open = MockOpen();

        when(() => releaseArtifact.id).thenReturn(macosArtifactId);
        when(() => argResults['platform']).thenReturn(releasePlatform.name);
        stubPreviewDownload();
        setupMacosShorebirdYaml();
        when(
          () => release.platforms,
        ).thenReturn({
          ReleasePlatform.macos: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });
        when(() => releaseArtifact.url).thenReturn(releaseArtifactUrl);
        when(() => releaseArtifact.arch).thenReturn('app');
        platform = platform.copyWith(operatingSystem: NativePlatform.macOS);
        when(
          () => open.newApplication(path: any(named: 'path')),
        ).thenAnswer((_) async => Stream.value(utf8.encode('hello world')));
      });

      group('when querying for release artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: 'app',
              platform: releasePlatform,
            ),
          ).called(1);
        });
      });

      group('when downloading release artifact fails', () {
        final exception = Exception('oops');
        setUp(() {
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: any(named: 'expectedSize'),
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenThrow(exception);
        });

        test('logs the failure and throws ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          final arch = releaseArtifact.arch;
          verify(
            () => logger.err(
              'Failed to download the $arch artifact: $exception',
            ),
          ).called(1);
          verify(
            () => logger.info('Re-run the command to try the download again.'),
          ).called(1);
        });
      });

      group('when extracting release artifact fails', () {
        final exception = Exception('oops');
        setUp(() {
          when(
            () => ditto.extract(
              source: any(named: 'source'),
              destination: any(named: 'destination'),
            ),
          ).thenThrow(exception);
        });

        test('logs the failure and throws ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => logger.err('Failed to download the app artifact: $exception'),
          ).called(1);
          expect(previewDirectory.listSync(recursive: true), isEmpty);
        });
      });

      test('refuses to publish a macOS app without shorebird.yaml', () async {
        setupMacosShorebirdYaml(includeYaml: false);
        await expectLater(
          runWithOverrides(command.run),
          throwsA(isA<ProcessExit>()),
        );
        expect(previewDirectory.listSync(), isEmpty);
        verifyNever(() => open.newApplication(path: any(named: 'path')));
      });

      test('opens and preserves the macOS staging bundle', () async {
        final channel = DeploymentTrack.staging.channel;
        final shorebirdYaml = setupMacosShorebirdYaml(channel: channel);
        when(() => argResults['track']).thenReturn(channel);

        expect(await runWithOverrides(command.run), ExitCode.success.code);

        expect(
          shorebirdYaml.readAsBytesSync(),
          utf8.encode(previewYaml(channel: channel)),
        );
        verify(() => open.newApplication(path: macosAppPath())).called(1);
      });

      test(
        'rejects a different track without changing the macOS bundle',
        () async {
          final shorebirdYaml = setupMacosShorebirdYaml();
          when(
            () => argResults['track'],
          ).thenReturn(DeploymentTrack.staging.channel);

          expect(await runWithOverrides(command.run), ExitCode.software.code);

          expect(shorebirdYaml.readAsBytesSync(), utf8.encode(previewYaml()));
          verify(() => progress.fail(stableTrackMismatch)).called(1);
          verifyNever(() => open.newApplication(path: any(named: 'path')));
        },
      );

      group('when process completes with exit code 0', () {
        test('completes successfully', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          verify(() => logger.info('hello world')).called(1);
          verify(() => open.newApplication(path: macosAppPath())).called(1);
          verify(() => logger.progress('Using stable track')).called(1);
        });
      });

      group('log output', () {
        const rawLogOutput = '''
2025-01-31 10:15:29.807 Df macos_sandbox[33557:2cc3d] [com.apple.network:] networkd_settings_read_from_file initialized networkd settings by reading plist directly

2025-01-31 10:15:29.807 Df macos_sandbox[33557:2cc3d] [com.apple.network:path] nw_path_libinfo_path_check [5E11C960-BB0A-456A-8024-620DAB6CCF17 Hostname#941210b4:0 tcp, legacy-socket, attribution: developer]
        libinfo check path: satisfied (Path is satisfied), interface: en0, ipv4, dns

2025-01-31 10:15:29.808 Df macos_sandbox[33557:2cc12] [dev.shorebird:updater::updater] [shorebird] Reporting successful launch.
2025-01-31 10:15:29.809 Df macos_sandbox[33557:2cc12] (FlutterMacOS) flutter: first café
  (Metal) second
2025-01-31 10:15:29.810 Df macos_sandbox[33557:2cc3d] [com.apple.network:] hidden
=== Messages dropped during live streaming (use `log show` to see what they were)
''';

        setUp(() {
          when(() => open.newApplication(path: any(named: 'path'))).thenAnswer(
            (_) async => Stream.fromIterable(
              // Small chunks, to split lines and the é.
              utf8.encode(rawLogOutput).map((byte) => [byte]),
            ),
          );
        });

        test('removes noisy lines from log output', () async {
          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));

          verify(
            () => logger.info(
              '''[dev.shorebird:updater::updater] [shorebird] Reporting successful launch.''',
            ),
          ).called(1);
          verifyNever(
            () => logger.info(
              any(that: contains('networkd_settings_read_from_file')),
            ),
          );
          verifyNever(
            () =>
                logger.info(any(that: contains('nw_path_libinfo_path_check'))),
          );
        });

        test('hides every line of a filtered entry', () async {
          await runWithOverrides(command.run);

          verifyNever(
            () => logger.info(any(that: contains('libinfo check path'))),
          );
        });

        test('shows every line of an entry that is not filtered', () async {
          await runWithOverrides(command.run);

          verifyInOrder([
            () => logger.info('(FlutterMacOS) flutter: first café'),
            () => logger.info('  (Metal) second'),
          ]);
        });

        test(
          'shows the dropped messages notice after a hidden entry',
          () async {
            await runWithOverrides(command.run);

            verify(
              () => logger.info(any(that: startsWith('=== Messages dropped'))),
            ).called(1);
          },
        );
      });

      group('non-UTF8 handling', () {
        test('handles non-UTF8 bytes in log stream without throwing', () async {
          // Create bytes with invalid UTF-8: 0xFF is not valid in UTF-8
          // Simulates a macOS log line with invalid bytes
          final invalidUtf8Bytes = [
            ...utf8.encode(
              '2025-01-31 09:53:22.889 Df app[22535:1d268] [shorebird] Hello',
            ),
            0xFF,
            0x0A, // newline
          ];
          when(() => open.newApplication(path: any(named: 'path'))).thenAnswer(
            (_) async => Stream.value(invalidUtf8Bytes),
          );

          final result = await runWithOverrides(command.run);
          expect(result, equals(ExitCode.success.code));
          // The invalid byte should be replaced with the replacement character
          verify(() => logger.info('[shorebird] Hello\uFFFD')).called(1);
        });
      });
    });

    group('windows', () {
      const releaseArtifactUrl = 'https://example.com/Release.zip';
      const releaseArtifactId = 42;

      late ReleaseArtifact windowsReleaseArtifact;
      late ShorebirdProcess shorebirdProcess;
      late Process process;
      late Windows windowsMock;

      R runWithOverrides<R>(
        R Function() body, {
        LocalAbi processAbi = const TestDesktopAbi(),
      }) {
        return HttpOverrides.runZoned(
          () => runScoped(
            body,
            values: {
              abiRef.overrideWith(() => processAbi),
              artifactManagerRef.overrideWith(() => artifactManager),
              authRef.overrideWith(() => auth),
              cacheRef.overrideWith(() => cache),
              codePushClientWrapperRef.overrideWith(
                () => codePushClientWrapper,
              ),
              httpClientRef.overrideWith(() => httpClient),
              loggerRef.overrideWith(() => logger),
              platformRef.overrideWith(() => platform),
              processRef.overrideWith(() => shorebirdProcess),
              shorebirdEnvRef.overrideWith(() => shorebirdEnv),
              shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
              windowsRef.overrideWith(() => windowsMock),
            },
          ),
        );
      }

      String executablePath() => p.join(
        previewAppPath(
          ReleasePlatform.windows,
          releaseArtifactId,
          extension: '.exe',
        ),
        'runner.exe',
      );

      List<int> executableHeader() {
        final bytes = Uint8List(72)..setAll(0, [0x4d, 0x5a]);
        ByteData.sublistView(bytes)
          ..setUint32(0x3c, 64, Endian.little)
          ..setUint32(64, 0x4550, Endian.little)
          ..setUint16(68, 0x8664, Endian.little);
        return bytes;
      }

      void setupWindowsPreviewApp({bool includeExecutable = true}) {
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer((invocation) async {
          final output =
              invocation.namedArguments[#outputDirectory] as Directory;
          File(p.join(output.path, 'data', 'app.so'))
            ..createSync(recursive: true)
            ..writeAsBytesSync(desktopElfHeader());
          File(p.join(output.path, 'data', 'flutter_assets', 'shorebird.yaml'))
            ..createSync(recursive: true)
            ..writeAsStringSync('app_id: $appId');
          if (includeExecutable) {
            File(
              p.join(output.path, 'runner.exe'),
            ).writeAsBytesSync(executableHeader());
          }
        });
      }

      setUp(() {
        shorebirdProcess = MockShorebirdProcess();
        process = MockProcess();
        windowsMock = MockWindows();
        when(
          () => shorebirdEnv.flutterDirectory,
        ).thenReturn(Directory.systemTemp.createTempSync());

        platform = platform.copyWith(operatingSystem: NativePlatform.windows);
        when(
          () => windowsMock.findExecutable(
            releaseDirectory: any(named: 'releaseDirectory'),
            projectName: any(named: 'projectName'),
          ),
        ).thenAnswer((invocation) {
          final dir = invocation.namedArguments[#releaseDirectory] as Directory;
          return Windows().findExecutable(releaseDirectory: dir);
        });
        windowsReleaseArtifact = MockReleaseArtifact();
        when(() => windowsReleaseArtifact.size).thenReturn(3);

        when(
          () => windowsReleaseArtifact.hash,
        ).thenReturn(stubArchiveHash);
        stubPreviewDownload();
        setupWindowsPreviewApp();

        when(
          () => process.stdout,
        ).thenAnswer((_) => Stream.value(utf8.encode('hello world')));
        when(
          () => process.stderr,
        ).thenAnswer((_) => Stream.value(utf8.encode('hello error')));
        when(
          () => process.exitCode,
        ).thenAnswer((_) => exitAfterOutput());

        when(
          () => shorebirdProcess.start(any(), any()),
        ).thenAnswer((_) async => process);

        when(() => windowsReleaseArtifact.id).thenReturn(releaseArtifactId);
        when(() => windowsReleaseArtifact.url).thenReturn(releaseArtifactUrl);
        when(() => windowsReleaseArtifact.arch).thenReturn('app');

        when(
          () => release.platforms,
        ).thenReturn({
          ReleasePlatform.windows: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });

        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: any(named: 'platform'),
          ),
        ).thenAnswer((_) async => windowsReleaseArtifact);
      });

      test('selects the native ARM64 archive for preview', () async {
        when(
          () => codePushClientWrapper.maybeGetReleaseArtifact(
            appId: appId,
            releaseId: releaseId,
            arch: 'win_archive_aarch64',
            platform: ReleasePlatform.windows,
          ),
        ).thenAnswer((_) async => windowsReleaseArtifact);
        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: any(named: 'platform'),
          ),
        ).thenThrow(ProcessExit(ExitCode.software.code));
        await expectLater(
          () => runWithOverrides(
            command.run,
            processAbi: const TestDesktopAbi(Abi.windowsArm64),
          ),
          throwsA(isA<ProcessExit>()),
        );
        verify(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: appId,
            releaseId: releaseId,
            arch: 'win_archive_aarch64',
            platform: ReleasePlatform.windows,
          ),
        ).called(1);
      });

      group('when getting release artifact fails', () {
        setUp(() {
          when(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: any(named: 'appId'),
              releaseId: any(named: 'releaseId'),
              arch: any(named: 'arch'),
              platform: any(named: 'platform'),
            ),
          ).thenThrow(ProcessExit(ExitCode.software.code));
        });

        test('propagates the ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: primaryWindowsReleaseArtifactArch,
              platform: ReleasePlatform.windows,
            ),
          ).called(1);
        });
      });

      group('when downloading release artifact fails', () {
        setUp(() {
          when(
            () => artifactManager.downloadPresignedArtifact(
              any(),
              expectedSize: any(named: 'expectedSize'),
              message: any(named: 'message'),
              outputPath: any(named: 'outputPath'),
            ),
          ).thenThrow(Exception('oops'));
        });

        test('logs the failure, removes the partial download, and throws '
            'ProcessExit', () async {
          await expectLater(
            runWithOverrides(command.run),
            throwsA(isA<ProcessExit>()),
          );
          verify(
            () => artifactManager.downloadPresignedArtifact(
              releaseArtifactUrl,
              expectedSize: 3,
              message: 'Downloading app',
              outputPath: any(
                named: 'outputPath',
                that: startsWith(previewDirectory.path),
              ),
            ),
          ).called(1);
          verify(
            () => logger.err(
              'Failed to download the app artifact: Exception: oops',
            ),
          ).called(1);
          verify(
            () => logger.info('Re-run the command to try the download again.'),
          ).called(1);
          // Nothing should be left behind that a later run would treat as a
          // cached artifact.
          expect(previewDirectory.listSync(recursive: true), isEmpty);
        });
      });

      test('rejects a Windows app without an executable', () async {
        setupWindowsPreviewApp(includeExecutable: false);

        await expectLater(
          runWithOverrides(command.run),
          throwsA(isA<ProcessExit>()),
        );
        expect(previewDirectory.listSync(), isEmpty);
        verifyNever(() => shorebirdProcess.start(any(), any()));
      });

      test('downloads and launches the selected Windows executable', () async {
        final result = await runWithOverrides(command.run);
        expect(result, equals(ExitCode.success.code));

        verify(
          () => artifactManager.downloadPresignedArtifact(
            releaseArtifactUrl,
            expectedSize: 3,
            message: 'Downloading app',
            outputPath: any(named: 'outputPath'),
          ),
        ).called(1);
        verify(() => shorebirdProcess.start(executablePath(), [])).called(1);
        verify(() => logger.info('hello world')).called(1);
        verify(() => logger.err('hello error')).called(1);
        verify(() => logger.progress('Using stable track')).called(1);
      });

      test(
        'rejects a different track without changing the Windows bundle',
        () async {
          when(
            () => argResults['track'],
          ).thenReturn(DeploymentTrack.staging.channel);

          expect(await runWithOverrides(command.run), ExitCode.software.code);

          final yaml = File(
            p.join(
              File(executablePath()).parent.path,
              'data',
              'flutter_assets',
              'shorebird.yaml',
            ),
          );
          expect(yaml.readAsBytesSync(), utf8.encode(previewYaml()));
          verify(() => progress.fail(stableTrackMismatch)).called(1);
          verifyNever(() => shorebirdProcess.start(any(), any()));
        },
      );

      test(
        'previews a validated x64 release on Arm when no Arm build exists',
        () async {
          when(
            () => codePushClientWrapper.maybeGetReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: 'win_archive_aarch64',
              platform: ReleasePlatform.windows,
            ),
          ).thenAnswer((_) async => null);
          final result = await runWithOverrides(
            command.run,
            processAbi: const TestDesktopAbi(Abi.windowsArm64),
          );
          expect(result, equals(ExitCode.success.code));
          verify(
            () => codePushClientWrapper.getReleaseArtifact(
              appId: appId,
              releaseId: releaseId,
              arch: primaryWindowsReleaseArtifactArch,
              platform: ReleasePlatform.windows,
            ),
          ).called(1);
          verify(() => shorebirdProcess.start(executablePath(), [])).called(1);
        },
      );

      test('handles non-UTF8 bytes in output without throwing', () async {
        // Create byte sequences with invalid UTF-8: 0xFF is not valid in UTF-8
        // "Hello" + 0xFF + "!" for stdout, "Error" + 0xFF + "!" for stderr
        when(
          () => process.stdout,
        ).thenAnswer(
          (_) => Stream.value([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0xFF, 0x21]),
        );
        when(
          () => process.stderr,
        ).thenAnswer(
          (_) => Stream.value([0x45, 0x72, 0x72, 0x6F, 0x72, 0xFF, 0x21]),
        );

        final result = await runWithOverrides(command.run);
        expect(result, equals(ExitCode.success.code));
        // The invalid bytes should be replaced with the replacement character
        verify(() => logger.info('Hello\uFFFD!')).called(1);
        verify(() => logger.err('Error\uFFFD!')).called(1);
      });
    });

    group('when no platform is specified', () {
      const iosReleaseArtifactUrl = 'https://example.com/runner.app';
      const macosReleaseArtifactUrl = 'https://example.com/sample.app';
      late Devicectl devicectl;
      late IOSDeploy iosDeploy;

      const androidReleaseArtifactUrl = 'https://example.com/release.aab';
      const androidPackageName = 'com.example.app';

      late ReleaseArtifact iosReleaseArtifact;
      late ReleaseArtifact androidReleaseArtifact;
      late ReleaseArtifact macosReleaseArtifact;

      late Adb adb;
      late Bundletool bundletool;
      late Process process;

      R runWithOverrides<R>(
        R Function() body, {
        LocalAbi processAbi = const TestDesktopAbi(),
      }) {
        return HttpOverrides.runZoned(
          () => runScoped(
            body,
            values: {
              abiRef.overrideWith(() => processAbi),
              adbRef.overrideWith(() => adb),
              artifactManagerRef.overrideWith(() => artifactManager),
              authRef.overrideWith(() => auth),
              bundletoolRef.overrideWith(() => bundletool),
              cacheRef.overrideWith(() => cache),
              codePushClientWrapperRef.overrideWith(
                () => codePushClientWrapper,
              ),
              devicectlRef.overrideWith(() => devicectl),
              httpClientRef.overrideWith(() => httpClient),
              iosDeployRef.overrideWith(() => iosDeploy),
              loggerRef.overrideWith(() => logger),
              platformRef.overrideWith(() => platform),
              shorebirdEnvRef.overrideWith(() => shorebirdEnv),
              shorebirdValidatorRef.overrideWith(() => shorebirdValidator),
            },
          ),
        );
      }

      setUp(() {
        adb = MockAdb();
        bundletool = MockBundleTool();
        process = MockProcess();
        devicectl = MockDevicectl();
        iosDeploy = MockIOSDeploy();
        iosReleaseArtifact = MockReleaseArtifact();
        when(() => iosReleaseArtifact.size).thenReturn(3);
        when(() => iosReleaseArtifact.hash).thenReturn(stubArchiveHash);
        when(() => iosReleaseArtifact.arch).thenReturn('runner');
        androidReleaseArtifact = MockReleaseArtifact();
        when(() => androidReleaseArtifact.size).thenReturn(3);
        when(() => androidReleaseArtifact.hash).thenReturn(stubArchiveHash);
        macosReleaseArtifact = MockReleaseArtifact();
        when(() => macosReleaseArtifact.size).thenReturn(3);
        when(() => macosReleaseArtifact.hash).thenReturn(stubArchiveHash);

        when(() => appleDevice.name).thenReturn('iPhone 12');
        when(() => appleDevice.udid).thenReturn('12345678-1234567890ABCDEF');
        when(
          () => artifactManager.downloadPresignedArtifact(
            any(),
            expectedSize: any(named: 'expectedSize'),
            message: any(named: 'message'),
            outputPath: any(named: 'outputPath'),
          ),
        ).thenAnswer((_) async => File(''));
        when(
          () => artifactManager.extractZip(
            zipFile: any(named: 'zipFile'),
            outputDirectory: any(named: 'outputDirectory'),
          ),
        ).thenAnswer((_) async {});

        when(
          () => devicectl.deviceForLaunch(deviceId: any(named: 'deviceId')),
        ).thenAnswer((_) async => null);
        when(
          () => devicectl.listAllIosDevices(),
        ).thenAnswer((_) async => []);
        when(
          () => devicectl.installAndLaunchApp(
            runnerAppDirectory: any(named: 'runnerAppDirectory'),
            device: any(named: 'device'),
          ),
        ).thenAnswer((_) async => ExitCode.success.code);
        when(() => iosDeploy.installIfNeeded()).thenAnswer((_) async {});
        when(
          () => iosDeploy.installAndLaunchApp(
            bundlePath: any(named: 'bundlePath'),
            deviceId: any(named: 'deviceId'),
          ),
        ).thenAnswer((_) async => ExitCode.success.code);
        when(() => release.platforms).thenReturn({
          ReleasePlatform.android: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.ios: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });

        when(() => iosReleaseArtifact.id).thenReturn(iosArtifactId);
        when(() => iosReleaseArtifact.url).thenReturn(iosReleaseArtifactUrl);

        when(() => macosReleaseArtifact.id).thenReturn(macosArtifactId);
        when(
          () => macosReleaseArtifact.url,
        ).thenReturn(macosReleaseArtifactUrl);

        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: ReleasePlatform.ios,
          ),
        ).thenAnswer((_) async => iosReleaseArtifact);

        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: ReleasePlatform.macos,
          ),
        ).thenAnswer((_) async => macosReleaseArtifact);

        when(() => androidReleaseArtifact.id).thenReturn(androidArtifactId);
        when(
          () => androidReleaseArtifact.url,
        ).thenReturn(androidReleaseArtifactUrl);

        when(
          () => codePushClientWrapper.getReleaseArtifact(
            appId: any(named: 'appId'),
            releaseId: any(named: 'releaseId'),
            arch: any(named: 'arch'),
            platform: ReleasePlatform.android,
          ),
        ).thenAnswer((_) async => androidReleaseArtifact);

        platform = platform.copyWith(operatingSystem: NativePlatform.macOS);
      });

      group('when the user chooses ios at the prompt', () {
        setUp(() {
          when(
            () => logger.chooseOne<String>(
              'Which platform would you like to preview?',
              choices: any(named: 'choices'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn(ReleasePlatform.ios.displayName);

          stubPreviewDownload();
          setupIOSShorebirdYaml();

          when(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('exits with success and calls install and launch app', () async {
          final exitCode = await runWithOverrides(command.run);
          expect(exitCode, equals(ExitCode.success.code));

          verify(
            () => iosDeploy.installAndLaunchApp(
              bundlePath: any(named: 'bundlePath'),
              deviceId: any(named: 'deviceId'),
            ),
          ).called(1);
        });

        group('when the android release is not sideloadable', () {
          setUp(() {
            final releaseWithAllPlatforms = MockRelease();
            when(() => releaseWithAllPlatforms.id).thenReturn(releaseId);
            when(
              () => releaseWithAllPlatforms.version,
            ).thenReturn(releaseVersion);
            when(() => releaseWithAllPlatforms.platforms).thenReturn({
              ReleasePlatform.ios: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
              ReleasePlatform.android: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
            });
            when(
              () => release.platforms,
            ).thenReturn({
              ReleasePlatform.ios: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
            });
            when(
              () => codePushClientWrapper.getReleases(
                appId: any(named: 'appId'),
                sideloadableOnly: true,
              ),
            ).thenAnswer((_) async => [release]);
            when(
              () =>
                  codePushClientWrapper.getReleases(appId: any(named: 'appId')),
            ).thenAnswer((_) async => [releaseWithAllPlatforms]);
          });

          test('warns about the platform and goes directly to iOS', () async {
            final exitCode = await runWithOverrides(command.run);
            expect(exitCode, equals(ExitCode.success.code));

            verify(
              () => logger.warn(
                '''The ${ReleasePlatform.android.displayName} artifact for this release is not previewable.''',
              ),
            ).called(1);
          });
        });
      });

      group('when the user chooses android at the prompt', () {
        const deviceId = '1234';

        setUp(() async {
          when(
            () => logger.chooseOne<String>(
              'Which platform would you like to preview?',
              choices: any(named: 'choices'),
              hint: any(named: 'hint'),
            ),
          ).thenReturn(ReleasePlatform.android.displayName);

          when(
            () => artifactManager.extractZip(
              zipFile: any(named: 'zipFile'),
              outputDirectory: any(named: 'outputDirectory'),
            ),
          ).thenAnswer(setupAndroidShorebirdYaml);

          when(() => argResults['device-id']).thenReturn(deviceId);

          when(
            () => bundletool.getPackageName(any()),
          ).thenAnswer((_) async => androidPackageName);
          when(
            () => bundletool.buildApks(
              bundle: any(named: 'bundle'),
              output: any(named: 'output'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => bundletool.installApks(
              apks: any(named: 'apks'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => adb.uninstallApp(
              package: any(named: 'package'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => adb.startApp(
              package: any(named: 'package'),
              deviceId: any(named: 'deviceId'),
            ),
          ).thenAnswer((_) async {});
          when(
            () => adb.latestLogTimestamp(deviceId: any(named: 'deviceId')),
          ).thenAnswer((_) async => '01-01 00:00:00.000');
          when(
            () => adb.logcat(
              filter: any(named: 'filter'),
              deviceId: any(named: 'deviceId'),
              since: any(named: 'since'),
            ),
          ).thenAnswer((_) async => process);
          when(() => process.stdout).thenAnswer((_) => const Stream.empty());
          when(() => process.stderr).thenAnswer((_) => const Stream.empty());
          when(() => releaseArtifact.url).thenReturn(androidReleaseArtifactUrl);
          when(
            () => process.exitCode,
          ).thenAnswer((_) async => ExitCode.success.code);

          final aab = await createAabFile(channel: null);
          when(() => androidReleaseArtifact.size).thenReturn(aab.lengthSync());
          when(() => androidReleaseArtifact.hash).thenReturn(
            sha256.convert(aab.readAsBytesSync()).toString(),
          );
        });

        test('exits with success and calls install and launch app', () async {
          final exitCode = await runWithOverrides(command.run);
          expect(exitCode, equals(ExitCode.success.code));

          verify(
            () => adb.uninstallApp(
              package: androidPackageName,
              deviceId: deviceId,
            ),
          ).called(1);
          verify(
            () => bundletool.installApks(
              apks: any(named: 'apks'),
              deviceId: deviceId,
            ),
          ).called(1);
        });

        group('when the ios release is not sideloadable', () {
          setUp(() {
            final releaseWithAllPlatforms = MockRelease();
            when(() => releaseWithAllPlatforms.id).thenReturn(releaseId);
            when(
              () => releaseWithAllPlatforms.version,
            ).thenReturn(releaseVersion);
            when(() => releaseWithAllPlatforms.platforms).thenReturn({
              ReleasePlatform.ios: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
              ReleasePlatform.android: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
            });
            when(
              () => release.platforms,
            ).thenReturn({
              ReleasePlatform.android: const ReleasePlatformDetails(
                status: ReleaseStatus.active,
              ),
            });
            when(
              () => codePushClientWrapper.getReleases(
                appId: any(named: 'appId'),
                sideloadableOnly: true,
              ),
            ).thenAnswer((_) async => [release]);
            when(
              () =>
                  codePushClientWrapper.getReleases(appId: any(named: 'appId')),
            ).thenAnswer((_) async => [releaseWithAllPlatforms]);
          });

          test('warns about it not being previewable', () async {
            final exitCode = await runWithOverrides(command.run);
            expect(exitCode, equals(ExitCode.success.code));

            verify(
              () => logger.warn(
                '''The ${ReleasePlatform.ios.displayName} artifact for this release is not previewable.''',
              ),
            ).called(1);
          });
        });
      });
    });
  });

  group('assertPreviewableReleases', () {
    late ShorebirdLogger logger;

    R runWithOverrides<R>(
      R Function() body, {
      LocalAbi processAbi = const TestDesktopAbi(),
    }) {
      return HttpOverrides.runZoned(
        () => runScoped(
          body,
          values: {
            abiRef.overrideWith(() => processAbi),
            loggerRef.overrideWith(() => logger),
          },
        ),
      );
    }

    setUp(() {
      logger = MockShorebirdLogger();
    });

    test('warns about non-previewable platforms', () {
      final releaseWithAllPlatforms = MockRelease();
      final release = MockRelease();

      when(() => releaseWithAllPlatforms.platforms).thenReturn({
        ReleasePlatform.android: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.ios: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.linux: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.macos: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.windows: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
      });

      when(() => release.platforms).thenReturn({
        ReleasePlatform.android: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.linux: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
        ReleasePlatform.windows: const ReleasePlatformDetails(
          status: ReleaseStatus.active,
        ),
      });

      runWithOverrides(
        () => assertPreviewableReleases(
          releaseWithAllPlatforms: releaseWithAllPlatforms,
          release: release,
          targetPlatform: null,
        ),
      );
      verify(
        () => logger.warn(
          '''The ${ReleasePlatform.ios.displayName} artifact for this release is not previewable.''',
        ),
      ).called(1);
      verify(
        () => logger.warn(
          '''The ${ReleasePlatform.macos.displayName} artifact for this release is not previewable.''',
        ),
      ).called(1);

      verifyNever(
        () => logger.warn(
          '''The ${ReleasePlatform.android.displayName} artifact for this release is not previewable.''',
        ),
      );
      verifyNever(
        () => logger.warn(
          '''The ${ReleasePlatform.linux.displayName} artifact for this release is not previewable.''',
        ),
      );
      verifyNever(
        () => logger.warn(
          '''The ${ReleasePlatform.windows.displayName} artifact for this release is not previewable.''',
        ),
      );
    });

    test(
      'exits early when user explicitly specifies a non-previewable platform',
      () async {
        final releaseWithAllPlatforms = MockRelease();
        final release = MockRelease();

        when(() => releaseWithAllPlatforms.platforms).thenReturn({
          ReleasePlatform.android: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.ios: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.linux: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.macos: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.windows: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });

        when(() => release.platforms).thenReturn({
          ReleasePlatform.android: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.linux: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
          ReleasePlatform.windows: const ReleasePlatformDetails(
            status: ReleaseStatus.active,
          ),
        });
        expect(
          () => runWithOverrides(
            () => assertPreviewableReleases(
              releaseWithAllPlatforms: releaseWithAllPlatforms,
              release: release,
              targetPlatform: ReleasePlatform.ios,
            ),
          ),
          throwsA(
            isA<ProcessExit>().having(
              (e) => e.exitCode,
              'exitCode',
              ExitCode.software.code,
            ),
          ),
        );
        verify(
          () => logger.err(
            '''The ${ReleasePlatform.ios.displayName} artifact for this release is not previewable.''',
          ),
        ).called(1);

        verifyNever(
          () => logger.warn(
            '''The ${ReleasePlatform.macos.displayName} artifact for this release is not previewable.''',
          ),
        );
        verifyNever(
          () => logger.warn(
            '''The ${ReleasePlatform.android.displayName} artifact for this release is not previewable.''',
          ),
        );
        verifyNever(
          () => logger.warn(
            '''The ${ReleasePlatform.linux.displayName} artifact for this release is not previewable.''',
          ),
        );
        verifyNever(
          () => logger.warn(
            '''The ${ReleasePlatform.windows.displayName} artifact for this release is not previewable.''',
          ),
        );
      },
    );
  });
}
