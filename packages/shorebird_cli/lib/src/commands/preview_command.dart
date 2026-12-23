// cspell:words devicectl endtemplate bryanoltman sideloadable previewable apks
// cspell:words bundletool
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:retry/retry.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/cache_pruning.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/app_scoped_command.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/shorebird_yaml.dart';
import 'package:shorebird_cli/src/deployment_track.dart';
import 'package:shorebird_cli/src/executables/devicectl/apple_device.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/extensions/directory.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/desktop_architecture.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_chooser.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:yaml/yaml.dart';

typedef _ExtractedPreview = ({Directory app, File executable});

/// Signals that the device being waited on has not come back yet, so [retry]
/// schedules another look.
class _DeviceStillUnreachable implements Exception {}

/// How many times to look for a paired device to come back before giving up.
/// With the default delay factor this spends roughly 40 seconds, which covers
/// walking over and unlocking the phone without stalling a scripted run.
const _deviceWaitMaxAttempts = 20;

/// {@template preview_command}
/// `shorebird preview` command.
/// {@endtemplate}
class PreviewCommand extends ShorebirdCommand {
  /// {@macro preview_command}
  PreviewCommand() {
    argParser
      ..addOption(
        'device-id',
        abbr: 'd',
        help:
            'The ID of the device or Android emulator to preview the release '
            "on. iOS simulators aren't supported yet.",
      )
      ..addOption(
        CommonArguments.appIdArg.name,
        help: CommonArguments.appIdArg.description,
      )
      ..addOption(CommonArguments.flavorArg.name, help: appScopedFlavorHelp)
      ..addOption(
        CommonArguments.releaseVersionArg.name,
        help: CommonArguments.releaseVersionArg.description,
      )
      ..addOption(
        'platform',
        allowed: ReleasePlatform.values.map((e) => e.name),
        allowedHelp: {
          for (final p in ReleasePlatform.values) p.name: p.displayName,
        },
        help: 'The platform of the release.',
      )
      ..addOption(
        'ks',
        help: '''
Specifies the path to the deployment keystore used to sign the APKs.
If you don't include this flag, bundletool attempts to sign your APKs with a debug signing key.
This is only applicable when previewing Android releases.''',
      )
      ..addOption(
        'ks-pass',
        help: '''
Specifies your keystore password.
If you specify a password in plain text, qualify it with pass:.
If you pass the path to a file that contains the password, qualify it with file:.
If you specify a keystore using the --ks flag you must also specify a password.
This is only applicable when previewing Android releases.''',
      )
      ..addOption(
        'ks-key-pass',
        help: '''
Specifies the password for the signing key. If you specify a password in plain text, qualify it with pass:.
If you pass the path to a file that contains the password, qualify it with file:.
If this password is identical to the one for the keystore itself, you can omit this flag.
This is only applicable when previewing Android releases.''',
      )
      ..addOption(
        'ks-key-alias',
        help: '''
Specifies the alias of the signing key you want to use.
This is only applicable when previewing Android releases.''',
      )
      ..addFlag(
        'staging',
        negatable: false,
        help:
            '''[DEPRECATED] Preview the release on the staging environment. Use --track=staging instead.''',
        hide: true,
      )
      ..addOption(
        'track',
        aliases: const ['channel'],
        help: 'The track configured in the release to preview.',
        defaultsTo: DeploymentTrack.stable.channel,
      );
  }

  /// Returns the platforms that can be previewed on the current OS.
  static List<ReleasePlatform> get supportedReleasePlatforms =>
      ReleasePlatform.values.where(_isPreviewableHere).toList();

  /// Whether a release built for [releasePlatform] can be launched from the
  /// machine running this command.
  ///
  /// A desktop preview runs the release's own executable, so only its own OS
  /// can launch it -- this used to exclude iOS alone, which left macOS in the
  /// list on Windows and Linux and let `--platform macos` past the guard
  /// there. Android is the exception: `adb` talks to the device from any host.
  static bool _isPreviewableHere(ReleasePlatform releasePlatform) =>
      switch (releasePlatform) {
        ReleasePlatform.android => true,
        ReleasePlatform.ios || ReleasePlatform.macos => platform.isMacOS,
        ReleasePlatform.linux => platform.isLinux,
        ReleasePlatform.windows => platform.isWindows,
      };

  @override
  String get name => 'preview';

  @override
  String get description => 'Preview a specific release on a device.';

  /// The deployment track to publish the patch to.
  DeploymentTrack get track => DeploymentTrack(results['track'] as String);

  @override
  Future<int> run() async {
    // TODO(bryanoltman): check preview target and run either
    // doctor.iosValidators or doctor.androidValidators as appropriate.
    try {
      await shorebirdValidator.validatePreconditions(
        checkUserIsAuthenticated: true,
      );
    } on PreconditionFailedException catch (error) {
      return reportPreconditionFailure(error);
    }

    _assertArgsAreValid();

    final (:appId, :errorCode) = await _resolveAppId();
    if (errorCode != null) return errorCode;
    if (appId == null) {
      logger.info('No apps found');
      return ExitCode.success.code;
    }

    final requestedPlatform = _requestedPlatform;
    final resolved = await _resolveRelease(
      appId: appId,
      requestedPlatform: requestedPlatform,
    );
    if (resolved == null) return ExitCode.usage.code;

    final releasePlatform = _resolvePlatform(
      release: resolved.release,
      allReleases: resolved.allReleases,
      requestedPlatform: requestedPlatform,
    );
    if (releasePlatform == null) return ExitCode.usage.code;

    return _installAndLaunch(
      appId: appId,
      release: resolved.release,
      releasePlatform: releasePlatform,
    );
  }

  /// The platform passed with `--platform`, if any.
  ReleasePlatform? get _requestedPlatform {
    final platformName = results['platform'] as String?;
    return platformName != null
        ? ReleasePlatform.values.byName(platformName)
        : null;
  }

  /// Rejects invalid argument combinations before anything is fetched.
  void _assertArgsAreValid() {
    if (results.wasParsed('staging')) {
      usageException(
        'The --staging flag has been removed. Use --track=staging instead.',
      );
    }
    _assertKeystoreArgsAreValid();
  }

  /// Validates the Android signing options (`--ks` and friends).
  void _assertKeystoreArgsAreValid() {
    final keystore = results['ks'] as String?;
    if (keystore == null) return;

    final keystorePassword = results['ks-pass'] as String?;
    final keyPassword = results['ks-key-pass'] as String?;
    final keyAlias = results['ks-key-alias'] as String?;

    if (keystorePassword == null) {
      usageException(
        '--ks requires --ks-pass (e.g. --ks-pass=pass:<password> or '
        '--ks-pass=file:<path>).',
      );
    }
    if (keyAlias == null) {
      usageException('--ks requires --ks-key-alias=<alias>.');
    }

    if (!keystorePassword.startsWith('pass:') &&
        !keystorePassword.startsWith('file:')) {
      usageException(
        '--ks-pass must start with "pass:" or "file:" '
        '(e.g. --ks-pass=pass:<password> or --ks-pass=file:<path>).',
      );
    }

    if (keyPassword != null &&
        !keyPassword.startsWith('pass:') &&
        !keyPassword.startsWith('file:')) {
      usageException(
        '--ks-key-pass must start with "pass:" or "file:" '
        '(e.g. --ks-key-pass=pass:<password> or --ks-key-pass=file:<path>).',
      );
    }
  }

  /// Determines which app to preview from `--app-id`, `--flavor` and
  /// shorebird.yaml, or a prompt.
  ///
  /// Returns a null `appId` if the user has no apps, and a non-null
  /// `errorCode` if `--flavor` can't be used.
  Future<({String? appId, int? errorCode})> _resolveAppId() async {
    final explicitAppId = results[CommonArguments.appIdArg.name] as String?;
    if (explicitAppId != null) return (appId: explicitAppId, errorCode: null);

    final flavor = results[CommonArguments.flavorArg.name] as String?;
    final shorebirdYaml = shorebirdEnv.getShorebirdYaml();
    if (shorebirdYaml == null) {
      if (flavor != null) {
        return (
          appId: null,
          errorCode: reportError(
            message:
                '--flavor needs a shorebird.yaml to read the app ID from. '
                'Run this from your Shorebird project, or pass --app-id '
                'instead.',
          ),
        );
      }
      return (appId: await promptForApp(), errorCode: null);
    }

    final flavorError = shorebirdYaml.unknownFlavorError(flavor);
    if (flavorError != null) {
      return (appId: null, errorCode: reportError(message: flavorError));
    }
    if (flavor != null) {
      return (appId: shorebirdYaml.getAppId(flavor: flavor), errorCode: null);
    }

    final flavors = shorebirdYaml.flavors;
    if (flavors == null) return (appId: shorebirdYaml.appId, errorCode: null);

    final chosenFlavor = logger.chooseOne<String>(
      'Which app flavor?',
      choices: flavors.keys.toList(),
      hint:
          'Pass --flavor=<flavor> to preview a specific flavor without '
          'prompting.',
    );
    return (appId: flavors[chosenFlavor], errorCode: null);
  }

  /// Chooses the release of [appId] to preview, from `--release-version` or a
  /// prompt, limited to releases previewable on [requestedPlatform] if one
  /// was passed.
  ///
  /// Also returns every release of [appId], including platforms that cannot
  /// be previewed, for [_resolvePlatform]. Logs why and returns null when no
  /// previewable release matches the arguments.
  Future<({Release release, List<Release> allReleases})?> _resolveRelease({
    required String appId,
    required ReleasePlatform? requestedPlatform,
  }) async {
    // The information if a platform is previewable or not is on
    // the artifacts, we would need to query for the artifacts for all platforms
    // in a release to be able to know if a platform is previewable or not.
    //
    // To avoid making too many requests, we instead ask for all releases two
    // times.
    //
    // When querying for releases, we can ask for sideloadable only
    //
    // When sideloadableOnly is true, the API will only return releases that
    // have at least one platform that is previewable, and will not return
    // platforms that are not previewable.
    //
    // But when sideloadableOnly is false, the API will return all releases
    // with all platforms, including those that are not previewable.
    //
    // With these two lists, we can now determine if a platform is previewable
    // or not, by making a difference between the two lists.
    final (allReleases, sideloadableReleases) = await (
      codePushClientWrapper.getReleases(appId: appId),
      codePushClientWrapper.getReleases(appId: appId, sideloadableOnly: true),
    ).wait;

    final platformReleases = sideloadableReleases
        .where(
          (r) =>
              requestedPlatform == null ||
              r.activePlatforms.contains(requestedPlatform),
        )
        .toList();

    if (platformReleases.isEmpty) {
      if (requestedPlatform != null) {
        logger.err(
          '''No previewable ${requestedPlatform.displayName} releases found for app $appId.''',
        );
        if (sideloadableReleases.isNotEmpty) {
          final otherPlatforms = sideloadableReleases
              .expand((r) => r.activePlatforms)
              .toSet()
              .map((p) => p.name)
              .join(', ');
          logger.info(
            '''Previewable releases exist for: $otherPlatforms. Pass --platform=<one of those> or omit --platform to choose interactively.''',
          );
        } else {
          logger.info(
            '''Create one with ${lightCyan.wrap('shorebird release ${requestedPlatform.name}')}.''',
          );
        }
      } else {
        logger
          ..err('No previewable releases found for app $appId.')
          ..info(
            '''Create one with ${lightCyan.wrap('shorebird release <platform>')}, or pass --app-id=<app-id> to preview a different app.''',
          );
      }
      return null;
    }

    final releaseVersion =
        results['release-version'] as String? ??
        promptForReleaseVersion(platformReleases);

    final release = platformReleases.firstWhereOrNull(
      (r) => r.version == releaseVersion,
    );

    if (release == null) {
      final versions = platformReleases.map((r) => r.version).join(', ');
      logger
        ..err('No previewable release found for version $releaseVersion.')
        ..info(
          '''Previewable versions: $versions. Pass one with --release-version=<version> or omit it to choose interactively.''',
        );
      return null;
    }

    return (release: release, allReleases: allReleases);
  }

  /// Chooses the platform of [release] to preview: [requestedPlatform] if one
  /// was passed, the only previewable platform, or a prompt.
  ///
  /// Logs why and returns null when none of the release's platforms can be
  /// previewed from this machine.
  ReleasePlatform? _resolvePlatform({
    required Release release,
    required List<Release> allReleases,
    required ReleasePlatform? requestedPlatform,
  }) {
    final availablePlatforms = release.activePlatforms
        .where((p) => supportedReleasePlatforms.contains(p))
        .toList();

    if (availablePlatforms.isEmpty) {
      final activePlatformsString = release.activePlatforms
          .map((p) => p.displayName)
          .join(', ');
      final supportedString = supportedReleasePlatforms
          .map((p) => p.displayName)
          .join(', ');
      logger
        ..err(
          '''Release ${release.version} only has $activePlatformsString artifacts, which cannot be previewed from ${platform.operatingSystem}.''',
        )
        ..info(
          '''Platforms previewable from this machine: $supportedString. iOS releases can only be previewed from macOS.''',
        );
      return null;
    }

    final releaseWithAllPlatforms = allReleases.firstWhere(
      (r) => r.id == release.id,
    );
    assertPreviewableReleases(
      releaseWithAllPlatforms: releaseWithAllPlatforms,
      release: release,
      targetPlatform: requestedPlatform,
    );

    // A --platform was already checked against the release's active
    // platforms when choosing the release in _resolveRelease.
    if (requestedPlatform != null) return requestedPlatform;
    if (availablePlatforms.length == 1) return availablePlatforms.first;
    return promptForPlatform(availablePlatforms);
  }

  /// Installs and launches [release] of [appId] on [releasePlatform].
  Future<int> _installAndLaunch({
    required String appId,
    required Release release,
    required ReleasePlatform releasePlatform,
  }) {
    final deviceId = results['device-id'] as String?;

    return switch (releasePlatform) {
      ReleasePlatform.android => installAndLaunchAndroid(
        appId: appId,
        release: release,
        deviceId: deviceId,
        track: track,
      ),
      ReleasePlatform.ios => installAndLaunchIos(
        appId: appId,
        release: release,
        deviceId: deviceId,
        track: track,
      ),
      ReleasePlatform.linux => installAndLaunchLinux(
        appId: appId,
        release: release,
        track: track,
      ),
      ReleasePlatform.macos => installAndLaunchMacos(
        appId: appId,
        release: release,
        track: track,
      ),
      ReleasePlatform.windows => installAndLaunchWindows(
        appId: appId,
        release: release,
        track: track,
      ),
    };
  }

  /// Prompts the user to choose an app to preview.
  Future<String?> promptForApp() async {
    final apps = await codePushClientWrapper.getApps();
    if (apps.isEmpty) return null;
    // Apps can share a display name, so tell those apart by their id.
    final seenNames = <String>{};
    final sharedNames = {
      for (final app in apps)
        if (!seenNames.add(app.displayName)) app.displayName,
    };
    final app = logger.chooseOne(
      'Which app would you like to preview?',
      choices: apps,
      display: (app) => sharedNames.contains(app.displayName)
          ? '${app.displayName} (${app.appId})'
          : app.displayName,
      hint:
          'Pass --app-id=<app-id> to preview a specific app without '
          'prompting.',
    );
    return app.appId;
  }

  /// Prompts the user to choose a release version to preview.
  String promptForReleaseVersion(List<Release> releases) {
    final release = chooseRelease(
      releases: releases,
      action: 'preview',
    );
    return release.version;
  }

  /// Prompts the user to choose a platform to preview.
  ReleasePlatform promptForPlatform(List<ReleasePlatform> platforms) {
    final platformNames = platforms.map((p) => p.displayName).toList();
    final platform = logger.chooseOne(
      'Which platform would you like to preview?',
      choices: platformNames,
      hint:
          'Pass --platform=<android|ios|...> to preview a specific platform '
          'without prompting.',
    );
    return ReleasePlatform.values.firstWhere((p) => p.displayName == platform);
  }

  /// Downloads and runs the given [release] the given [appId] on Linux.
  // TODO(eseidel): Unlike mobile, desktop preview doesn't clear app state
  // or previously downloaded patches. Consider clearing state to match
  // the mobile behavior.
  Future<int> installAndLaunchLinux({
    required String appId,
    required Release release,
    required DeploymentTrack track,
  }) async {
    const platform = ReleasePlatform.linux;
    final preview = await _downloadReleaseApp(
      appId: appId,
      release: release,
      platform: platform,
      arch: DesktopArchitecture.artifact(
        primaryLinuxReleaseArtifactArch,
        DesktopArchitecture.native('linux'),
      ),
    );

    if (!await _useTrackOnApp(
      platform: platform,
      appDirectory: preview.app,
      track: track,
    )) {
      return ExitCode.software.code;
    }

    await process.run('chmod', ['+x', preview.executable.path]);

    return startAndForwardOutput(preview.executable.path);
  }

  /// Downloads and runs the given [release] the given [appId] on Windows.
  // TODO(eseidel): Unlike mobile, desktop preview doesn't clear app state
  // or previously downloaded patches. Consider clearing state to match
  // the mobile behavior.
  Future<int> installAndLaunchWindows({
    required String appId,
    required Release release,
    required DeploymentTrack track,
  }) async {
    const platform = ReleasePlatform.windows;
    // This machine's own build when the release has one; otherwise the x64
    // build, which Windows on Arm runs under emulation.
    final nativeArch = windowsReleaseArtifactArch(
      DesktopArchitecture.native('windows'),
    );
    final hasNativeBuild =
        nativeArch == primaryWindowsReleaseArtifactArch ||
        await codePushClientWrapper.maybeGetReleaseArtifact(
              appId: appId,
              releaseId: release.id,
              arch: nativeArch,
              platform: platform,
            ) !=
            null;
    final preview = await _downloadReleaseApp(
      appId: appId,
      release: release,
      platform: platform,
      arch: hasNativeBuild ? nativeArch : primaryWindowsReleaseArtifactArch,
      fileExtension: 'exe',
    );

    if (!await _useTrackOnApp(
      platform: platform,
      appDirectory: preview.app,
      track: track,
    )) {
      return ExitCode.software.code;
    }

    return startAndForwardOutput(preview.executable.path);
  }

  /// Installs and launches the release on macOS.
  // TODO(eseidel): Unlike mobile, desktop preview doesn't clear app state
  // or previously downloaded patches. Consider clearing state to match
  // the mobile behavior.
  Future<int> installAndLaunchMacos({
    required String appId,
    required Release release,
    required DeploymentTrack track,
  }) async {
    const platform = ReleasePlatform.macos;
    final (app: appDirectory, executable: _) = await _downloadReleaseApp(
      appId: appId,
      release: release,
      platform: platform,
      arch: 'app',
      fileExtension: 'app',
      extract: (archive, outputDirectory) => ditto.extract(
        source: archive.path,
        destination: outputDirectory.path,
      ),
    );

    if (!await _useTrackOnApp(
      platform: platform,
      appDirectory: appDirectory,
      track: track,
    )) {
      return ExitCode.software.code;
    }

    final logs = await open.newApplication(path: appDirectory.path);
    final completer = Completer<void>();

    // Filter out extra noise from the logs.
    final logFilters = [
      RegExp(r'\[com\.apple.*\]'),
      RegExp(r'\(RunningBoardServices\)'),
      RegExp(r'\(CoreFoundation\)'),
      RegExp(r'\(TCC\)'),
      RegExp(r'\(Metal\)'),
      RegExp('^Timestamp'),
      RegExp('^Filtering the log data'),
    ];

    // Removes the log prefix from the log line.
    // Example log line:
    // ignore: lines_longer_than_80_chars
    // 2025-01-31 09:53:22.889 Df macos_sandbox[22535:1d268] [dev.shorebird:updater::cache::patch_manager] [shorebird] No public key provided, skipping signature verification
    final prefixRegex = RegExp(
      r'^[\d-]+\W+[\d:\.]+\W+\w+\W+\w+\[[\da-f]+:[\da-f]+\]',
    );
    String removeLogPrefix(String line) {
      return line.trim().replaceFirst(prefixRegex, '').trim();
    }

    // TODO(eseidel): Use startAndForwardOutput instead?
    // This doesn't seem to handle stderr, maybe it should?
    // Use allowMalformed to handle non-UTF8 bytes in log stream output.
    const decoder = Utf8Decoder(allowMalformed: true);
    logs.listen((log) {
      final logLine = decoder.convert(log);
      if (logFilters.any((filter) => filter.hasMatch(logLine))) {
        return;
      }

      logger.info(removeLogPrefix(logLine));
    }, onDone: completer.complete);

    return completer.future.then((_) => ExitCode.success.code);
  }

  /// Installs and launches the release on Android.
  Future<int> installAndLaunchAndroid({
    required String appId,
    required Release release,
    required DeploymentTrack track,
    String? deviceId,
  }) async {
    const platform = ReleasePlatform.android;

    final keystore = results['ks'] as String?;
    final keystorePassword = results['ks-pass'] as String?;
    final keyPassword = results['ks-key-pass'] as String?;
    final keyAlias = results['ks-key-alias'] as String?;

    // getReleaseArtifact reports its own failure and throws ProcessExit.
    final releaseAabArtifact = await codePushClientWrapper.getReleaseArtifact(
      appId: appId,
      releaseId: release.id,
      arch: 'aab',
      platform: platform,
    );

    final String expectedHash;
    try {
      expectedHash = _validatedExpectedHash(releaseAabArtifact);
    } on Exception catch (error) {
      reportDownloadFailure(releaseAabArtifact, error);
    }

    final aabFile = File(
      getArtifactPath(
        appId: appId,
        release: release,
        artifact: releaseAabArtifact,
        platform: platform,
        fileExtension: 'preview.aab',
      ),
    );

    final isValidCachedAab =
        FileSystemEntity.typeSync(aabFile.path, followLinks: false) ==
            FileSystemEntityType.file &&
        aabFile.lengthSync() == releaseAabArtifact.size &&
        await _sha256Of(aabFile) == expectedHash;

    if (!isValidCachedAab) {
      Directory? stagingDirectory;
      try {
        aabFile.parent.createSync(recursive: true);
        stagingDirectory = aabFile.parent.createTempSync(
          Cache.previewStagingPrefix,
        );
        final downloaded = await artifactManager.downloadPresignedArtifact(
          releaseAabArtifact.url,
          expectedSize: releaseAabArtifact.size,
          message: 'Downloading ${releaseAabArtifact.arch}',
          outputPath: p.join(stagingDirectory.path, 'artifact.aab'),
        );
        await _verifyArtifactDigest(
          downloaded,
          releaseAabArtifact,
          expectedHash,
        );
        downloaded.renameSync(aabFile.path);
      } on Exception catch (error) {
        reportDownloadFailure(releaseAabArtifact, error);
      } finally {
        stagingDirectory?.deleteTemporarySync();
      }
    }

    if (!await _useTrack(
      track,
      () => _requireAabTrack(aabFile, track),
    )) {
      return ExitCode.software.code;
    }

    final apksPath = getArtifactPath(
      appId: appId,
      release: release,
      artifact: releaseAabArtifact,
      platform: platform,
      fileExtension: 'preview.apks',
    );

    if (File(apksPath).existsSync()) File(apksPath).deleteSync();

    late String package;
    if (!await _runStep('Extracting metadata', () async {
      package = await bundletool.getPackageName(aabFile.path);
    })) {
      return ExitCode.software.code;
    }

    final apksLink = link(uri: Uri.parse(apksPath));
    if (!await _runStep(
      'Building apks',
      () => bundletool.buildApks(
        bundle: aabFile.path,
        output: apksPath,
        keystore: keystore,
        keystorePassword: keystorePassword,
        keyPassword: keyPassword,
        keyAlias: keyAlias,
      ),
      completeMessage: 'Built apks: ${cyan.wrap(apksLink)}',
    )) {
      return ExitCode.software.code;
    }

    logger.info(
      'This will reinstall the app and clear its data on the device.',
    );
    if (!await _runStep(
      'Installing apks',
      () async {
        await adb.uninstallApp(package: package, deviceId: deviceId);
        await bundletool.installApks(apks: apksPath, deviceId: deviceId);
      },
    )) {
      return ExitCode.software.code;
    }

    // The app can log everything it logs at startup before `adb logcat`
    // attaches, so the log is read from the moment before launch rather than
    // from whenever logcat happens to start.
    String? logsSince;
    if (!await _runStep('Starting app', () async {
      logsSince = await adb.latestLogTimestamp(deviceId: deviceId);
      await adb.startApp(package: package, deviceId: deviceId);
    })) {
      return ExitCode.software.code;
    }

    final process = await adb.logcat(
      filter: 'flutter',
      deviceId: deviceId,
      since: logsSince,
    );
    // adb logcat sometimes lets non-utf8 characters through, so we need to
    // not crash when it does.
    const decoder = Utf8Decoder(allowMalformed: true);
    process.stdout.listen((event) {
      logger.info(decoder.convert(event));
    });
    process.stderr.listen((event) {
      logger.err(decoder.convert(event));
    });

    return process.exitCode;
  }

  /// Installs and launches the release on iOS.
  Future<int> installAndLaunchIos({
    required String appId,
    required Release release,
    required DeploymentTrack track,
    String? deviceId,
  }) async {
    const platform = ReleasePlatform.ios;
    final (app: runnerDirectory, executable: _) = await _downloadReleaseApp(
      appId: appId,
      release: release,
      platform: platform,
      arch: 'runner',
      fileExtension: 'app',
    );

    if (!await _useTrackOnApp(
      platform: platform,
      appDirectory: runnerDirectory,
      track: track,
    )) {
      return ExitCode.software.code;
    }

    await iosDeploy.installIfNeeded();
    try {
      var deviceLocateProgress = logger.progress('Locating device for run');
      AppleDevice? deviceForLaunch;
      // Try to find a device using devicectl first. If that fails, fall back to
      // ios-deploy.
      if (deviceId != null) {
        final deviceCtlDevices = await devicectl.listAvailableIosDevices();
        deviceForLaunch = deviceCtlDevices.firstWhereOrNull(
          (device) => device.udid == deviceId,
        );
      } else {
        deviceForLaunch = await devicectl.deviceForLaunch();
      }

      // Before falling back to ios-deploy, check if devicectl knows about a
      // matching iOS 17+ device that is paired but currently unreachable
      // (locked, screen off, or off the local network when wireless debugging
      // is in use). ios-deploy does not work with iOS 17 or later, so the
      // fallback would just produce an opaque failure. Wait for the device
      // instead.
      if (deviceForLaunch == null) {
        final unreachable = await _findUnreachableIos17OrLaterDevice(
          deviceId: deviceId,
        );
        if (unreachable != null) {
          final description =
              '${unreachable.name} (iOS '
              '${unreachable.osVersionString ?? 'unknown'})';
          // The hint is what tells the user to go unlock the phone, so it has
          // to survive on screen while they do. A live progress repaints its
          // line every 80ms and would scribble over it, so close this one
          // before writing and open the wait's own afterwards.
          deviceLocateProgress.cancel();
          logger.info(
            '''
This usually means the device is locked, or that wireless debugging dropped because the screen turned off.

Unlock the device, or connect it via USB, and the preview will continue on its own.

Skipping the ios-deploy fallback because it does not support iOS 17 or later.''',
          );
          deviceLocateProgress = logger.progress(
            'Waiting for $description to become reachable',
          );
          deviceForLaunch = await _waitForDeviceToBecomeReachable(
            udid: unreachable.udid,
          );
          if (deviceForLaunch == null) {
            deviceLocateProgress.fail(
              '$description did not become reachable.',
            );
            return ExitCode.software.code;
          }
        }
      }

      final shouldUseDeviceCtl = deviceForLaunch != null;

      final progressCompleteMessage = deviceForLaunch != null
          ? 'Using device ${deviceForLaunch.name}'
          : '''No iOS 17+ device found, looking for devices running iOS 16 or lower''';
      deviceLocateProgress.complete(progressCompleteMessage);
      if (deviceForLaunch == null) logger.info(iosSimulatorNotSupportedMessage);

      logger.info(
        'This will reinstall the app and clear its data on the device.',
      );
      final int installExitCode;
      if (shouldUseDeviceCtl) {
        logger.detail(
          '''Using devicectl to install and launch on device ${deviceForLaunch.udid}.''',
        );
        installExitCode = await devicectl.installAndLaunchApp(
          runnerAppDirectory: runnerDirectory,
          device: deviceForLaunch,
        );
      } else {
        logger.detail('Using ios-deploy to install and launch.');
        installExitCode = await iosDeploy.installAndLaunchApp(
          bundlePath: runnerDirectory.path,
          deviceId: deviceId,
        );
      }

      return installExitCode;
    } on Exception catch (error, stackTrace) {
      logger.detail('Error launching app. $error $stackTrace');
      return ExitCode.software.code;
    }
  }

  /// Printed when no iOS 17+ device is found, since people without a phone
  /// expect a running simulator to be used.
  @visibleForTesting
  static const iosSimulatorNotSupportedMessage =
      "`shorebird preview` doesn't support the iOS simulator yet: Shorebird "
      "releases are release builds, which Flutter doesn't build for the "
      'simulator. Use a physical iPhone or iPad.';

  /// Returns a paired iOS 17+ device that devicectl knows about but cannot
  /// currently reach (e.g. locked, screen off, off Wi-Fi while wireless
  /// debugging), or `null` if no such device exists. When [deviceId] is
  /// provided, only a device with that UDID is considered.
  ///
  /// If devicectl can't be queried for any reason, returns `null` so the
  /// caller can fall through to its existing behavior rather than surface a
  /// hint based on partial information.
  Future<AppleDevice?> _findUnreachableIos17OrLaterDevice({
    String? deviceId,
  }) async {
    final List<AppleDevice> all;
    try {
      all = await devicectl.listAllIosDevices();
    } on Exception catch (error, stackTrace) {
      logger.detail('listAllIosDevices failed: $error $stackTrace');
      return null;
    }

    final unreachableModern = all.where((device) {
      if (device.isAvailable) return false;
      final version = device.osVersion;
      return version != null && version.major >= 17;
    });

    if (deviceId != null) {
      return unreachableModern.firstWhereOrNull((d) => d.udid == deviceId);
    }
    return unreachableModern.firstOrNull;
  }

  /// The delay between looks while waiting for a paired device to come back,
  /// doubling after every attempt up to two seconds. Settable for testing.
  @visibleForTesting
  Duration deviceWaitDelayFactor = const Duration(seconds: 1);

  /// Polls devicectl until the device with [udid] is reachable, or returns
  /// `null` once the attempts run out or devicectl fails in a way retrying
  /// cannot fix.
  ///
  /// This waits rather than prompting so a locked phone behaves the same way
  /// with and without a terminal. Unlocking it is the user's move either way,
  /// and a prompt would hang a scripted run where this times out.
  Future<AppleDevice?> _waitForDeviceToBecomeReachable({
    required String udid,
  }) async {
    try {
      return await retry(
        () async {
          final devices = await devicectl.listAvailableIosDevices();
          final device = devices.firstWhereOrNull((d) => d.udid == udid);
          if (device == null) throw _DeviceStillUnreachable();
          return device;
        },
        retryIf: (e) => e is _DeviceStillUnreachable || e is DevicectlException,
        maxAttempts: _deviceWaitMaxAttempts,
        delayFactor: deviceWaitDelayFactor,
        maxDelay: const Duration(seconds: 2),
      );
    } on Exception catch (error, stackTrace) {
      logger.detail('waiting for device $udid gave up: $error $stackTrace');
      return null;
    }
  }

  static final _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');
  static final _unsafeArtifactNameChars = RegExp(r'[\x00-\x1f\x7f/\\]');

  static String _validatedExpectedHash(ReleaseArtifact artifact) {
    if (artifact.hash.length != 64 ||
        !_sha256HexPattern.hasMatch(artifact.hash)) {
      throw FormatException(
        'Release artifact ${artifact.id} has an invalid SHA-256 hash; '
        'expected exactly 64 hexadecimal characters.',
      );
    }
    return artifact.hash.toLowerCase();
  }

  static Future<String> _sha256Of(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  static Future<void> _verifyArtifactDigest(
    File file,
    ReleaseArtifact artifact,
    String expectedHash,
  ) async {
    final actualHash = await _sha256Of(file);
    if (actualHash != expectedHash) {
      throw FormatException(
        'Release artifact ${artifact.id} failed SHA-256 verification: '
        'expected $expectedHash, got $actualHash.',
      );
    }
  }

  /// Resolves the artifact path and optionally records its use for pruning.
  String getArtifactPath({
    required String appId,
    required Release release,
    required ReleaseArtifact artifact,
    required ReleasePlatform platform,
    String? fileExtension,
    bool recordUse = true,
  }) {
    final previewDirectory = cache.getPreviewDirectory(appId);
    final ext = fileExtension != null ? '.$fileExtension' : '';
    final fileName = '${platform.name}_${release.version}_${artifact.id}$ext';
    if (release.version.isEmpty ||
        release.version.contains('..') ||
        _unsafeArtifactNameChars.hasMatch(fileName)) {
      throw const FormatException('Invalid preview artifact path.');
    }
    final path = p.join(previewDirectory.path, fileName);
    if (!p.isWithin(
      p.canonicalize(previewDirectory.path),
      p.canonicalize(path),
    )) {
      throw const FormatException('Invalid preview artifact path.');
    }
    if (recordUse) cache.markPreviewUsed(path);
    return path;
  }

  /// Downloads the app artifact [arch] of [release] for [platform] into the
  /// preview cache and returns the app and its validated executable.
  ///
  /// Throws [ProcessExit] if the artifact can't be fetched or downloaded.
  Future<_ExtractedPreview> _downloadReleaseApp({
    required String appId,
    required Release release,
    required ReleasePlatform platform,
    required String arch,
    String? fileExtension,
    Future<void> Function(File archive, Directory outputDirectory)? extract,
  }) async {
    // getReleaseArtifact reports its own failure and throws ProcessExit.
    final artifact = await codePushClientWrapper.getReleaseArtifact(
      appId: appId,
      releaseId: release.id,
      arch: arch,
      platform: platform,
    );

    final cacheDirectory = Directory(
      getArtifactPath(
        appId: appId,
        release: release,
        artifact: artifact,
        platform: platform,
        fileExtension: 'preview',
        recordUse: false,
      ),
    );
    final appName =
        '${p.basenameWithoutExtension(cacheDirectory.path)}'
        '${fileExtension == null ? '' : '.$fileExtension'}';

    return _downloadAndExtractIfNeeded(
      artifact: artifact,
      releaseId: release.id,
      platform: platform,
      cacheDirectory: cacheDirectory,
      archiveKey: arch,
      appName: appName,
      extract: extract,
    );
  }

  /// Runs [body] under a progress labeled [message], completing it with
  /// [completeMessage] on success. On an exception, fails the progress with
  /// the error and returns false.
  Future<bool> _runStep(
    String message,
    Future<void> Function() body, {
    String? completeMessage,
  }) async {
    final progress = logger.progress(message);
    try {
      await body();
      progress.complete(completeMessage);
      return true;
    } on Exception catch (error) {
      progress.fail('$error');
      return false;
    }
  }

  /// Checks that [track] matches the track configured in the release.
  Future<bool> _useTrack(
    DeploymentTrack track,
    Future<void> Function() verifyTrack,
  ) => _runStep('Using $track track', verifyTrack);

  Future<bool> _useTrackOnApp({
    required ReleasePlatform platform,
    required Directory appDirectory,
    required DeploymentTrack track,
  }) => _useTrack(track, () async {
    withPreviewCacheLock(appDirectory.parent.parent.parent, () {
      final yaml = File(
        p.joinAll([appDirectory.path, ..._shorebirdYamlPaths[platform]!]),
      );
      _requireBundledTrack(yaml, track);
    });
  });

  /// The path of shorebird.yaml inside an extracted app, relative to the
  /// app's root directory. Android is not listed: its shorebird.yaml lives
  /// inside the .aab, see [_requireAabTrack].
  static const _shorebirdYamlPaths = <ReleasePlatform, List<String>>{
    ReleasePlatform.linux: ['data', 'flutter_assets', 'shorebird.yaml'],
    ReleasePlatform.windows: ['data', 'flutter_assets', 'shorebird.yaml'],
    ReleasePlatform.ios: [
      'Frameworks',
      'App.framework',
      'flutter_assets',
      'shorebird.yaml',
    ],
    ReleasePlatform.macos: [
      'Contents',
      'Frameworks',
      'App.framework',
      'Resources',
      'flutter_assets',
      'shorebird.yaml',
    ],
  };

  /// Reads the configured track from a temporary extraction of the AAB.
  Future<void> _requireAabTrack(File aabFile, DeploymentTrack track) async {
    final temporary = Directory.systemTemp.createTempSync();
    try {
      await artifactManager.extractZip(
        zipFile: aabFile,
        outputDirectory: temporary,
      );
      final yaml = File(
        p.join(
          temporary.path,
          'base',
          'assets',
          'flutter_assets',
          'shorebird.yaml',
        ),
      );
      _requireBundledTrack(yaml, track);
    } finally {
      temporary.deleteTemporarySync();
    }
  }

  static void _requireBundledTrack(File yaml, DeploymentTrack track) {
    final channel = _readBundledChannel(yaml);
    if (channel != track.channel) {
      throw FormatException(
        'This release uses the ${jsonEncode(channel)} track. '
        'Set --track to that track, or choose a release configured for '
        '${jsonEncode(track.channel)}.',
      );
    }
  }

  /// Stages the archive and extracted app next to the cache entry. The
  /// completion record and app are published together with a directory rename.
  /// The record stays outside the app bundle and describes cache readiness.
  Future<_ExtractedPreview> _downloadAndExtractIfNeeded({
    required ReleaseArtifact artifact,
    required int releaseId,
    required ReleasePlatform platform,
    required Directory cacheDirectory,
    required String archiveKey,
    required String appName,
    Future<void> Function(File archive, Directory outputDirectory)? extract,
  }) async {
    final String expectedHash;
    try {
      expectedHash = _validatedExpectedHash(artifact);
    } on Exception catch (error) {
      reportDownloadFailure(artifact, error);
    }
    const readyFileName = 'ready.json';
    final readiness = jsonEncode({
      'schema': 1,
      'release_id': releaseId,
      'artifact_id': artifact.id,
      'platform': platform.name,
      'arch': artifact.arch,
      'archive_key': archiveKey,
      'hash': expectedHash,
      'size': artifact.size,
    });
    final appDirectory = Directory(p.join(cacheDirectory.path, appName));
    final readyFile = File(p.join(cacheDirectory.path, readyFileName));

    File? readReadyExecutable() {
      try {
        if (!readyFile.existsSync() ||
            readyFile.readAsStringSync() != readiness) {
          return null;
        }
        return _validatePreviewLayout(platform, appDirectory, archiveKey);
      } on Object {
        return null;
      }
    }

    final parent = cacheDirectory.parent;
    final previewsRoot = parent.parent;
    Directory? stagingDirectory;
    try {
      final cached = withPreviewCacheLock(previewsRoot, () {
        final executable = readReadyExecutable();
        if (executable != null) {
          cache.markPreviewUsed(cacheDirectory.path);
        } else {
          // Pruning can remove an empty app directory before staging starts.
          parent.createSync(recursive: true);
          stagingDirectory = parent.createTempSync(Cache.previewStagingPrefix);
        }
        return executable;
      });
      if (cached != null) return (app: appDirectory, executable: cached);

      final staging = stagingDirectory!;
      final entry = Directory(p.join(staging.path, 'entry'));
      final stagedApp = Directory(p.join(entry.path, appName))
        ..createSync(recursive: true);
      final archiveFile = await artifactManager.downloadPresignedArtifact(
        artifact.url,
        expectedSize: artifact.size,
        message: 'Downloading ${artifact.arch}',
        outputPath: p.join(staging.path, 'artifact.zip'),
      );
      await _verifyArtifactDigest(archiveFile, artifact, expectedHash);
      if (extract != null) {
        await extract(archiveFile, stagedApp);
      } else {
        await artifactManager.extractZip(
          zipFile: archiveFile,
          outputDirectory: stagedApp,
        );
      }
      final stagedExecutable = _validatePreviewLayout(
        platform,
        stagedApp,
        archiveKey,
      );
      File(p.join(entry.path, readyFileName)).writeAsStringSync(
        readiness,
        flush: true,
      );

      final executable = withPreviewCacheLock(previewsRoot, () {
        final cached = readReadyExecutable();
        if (cached != null) {
          cache.markPreviewUsed(cacheDirectory.path);
          return cached;
        }

        // Replacing a nonempty directory is not portable. Move an invalid
        // entry into our private workspace under the lock before publishing.
        final path = cacheDirectory.path;
        final existing = switch (FileSystemEntity.typeSync(
          path,
          followLinks: false,
        )) {
          FileSystemEntityType.directory => cacheDirectory,
          FileSystemEntityType.file => File(path),
          FileSystemEntityType.link => Link(path),
          _ => null,
        };
        existing?.renameSync(p.join(staging.path, 'previous'));
        entry.renameSync(path);
        cache.markPreviewUsed(path);
        return File(
          p.join(
            appDirectory.path,
            p.relative(stagedExecutable.path, from: stagedApp.path),
          ),
        );
      });
      return (app: appDirectory, executable: executable);
    } on Exception catch (error) {
      reportDownloadFailure(artifact, error);
    } finally {
      stagingDirectory?.deleteTemporarySync();
    }
  }

  static File _linuxPreviewExecutable(Directory appDirectory) {
    for (final file
        in appDirectory.listSync(followLinks: false).whereType<File>()) {
      final input = file.openSync();
      try {
        final magic = input.readSync(4);
        if (const ListEquality<int>().equals(magic, [0x7f, 0x45, 0x4c, 0x46])) {
          return file;
        }
      } finally {
        input.closeSync();
      }
    }
    throw const FormatException('The Linux app is missing its executable.');
  }

  static File _validatePreviewLayout(
    ReleasePlatform platform,
    Directory appDirectory,
    String archiveKey,
  ) {
    File appFile(List<String> path) =>
        File(p.joinAll([appDirectory.path, ...path]));

    void requireFile(File file) {
      if (!file.existsSync()) {
        throw FormatException(
          'The ${platform.displayName} app is missing '
          '${p.relative(file.path, from: appDirectory.path)}.',
        );
      }
    }

    void requireExecutable(File file) {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          file.lengthSync() == 0) {
        throw FormatException(
          'The ${platform.displayName} app has an invalid executable.',
        );
      }
    }

    final File executable;
    switch (platform) {
      case ReleasePlatform.linux:
        final architecture = DesktopArchitecture.native('linux');
        executable = _linuxPreviewExecutable(appDirectory);
        DesktopArchitecture.validateBinary(executable, architecture);
        DesktopArchitecture.validateBinary(
          appFile(['lib', 'libapp.so']),
          architecture,
        );
      case ReleasePlatform.windows:
        final architecture = archiveKey == primaryWindowsReleaseArtifactArch
            ? Arch.x86_64
            : Arch.arm64;
        executable = windows.findExecutable(releaseDirectory: appDirectory);
        requireExecutable(executable);
        DesktopArchitecture.validateBinary(
          executable,
          architecture,
          portableExecutable: true,
        );
        DesktopArchitecture.validateBinary(
          appFile(['data', 'app.so']),
          architecture,
        );
      case ReleasePlatform.ios:
      case ReleasePlatform.macos:
        final isMacos = platform == ReleasePlatform.macos;
        final infoPlist = appFile([if (isMacos) 'Contents', 'Info.plist']);
        requireFile(infoPlist);
        final Object? executableName;
        try {
          executableName = Plist(
            file: infoPlist,
          ).properties['CFBundleExecutable'];
        } on Object {
          throw const FormatException('The app has an invalid Info.plist.');
        }
        if (executableName is! String ||
            executableName.isEmpty ||
            executableName == '.' ||
            executableName == '..' ||
            executableName.contains(RegExp(r'[/\\]'))) {
          throw FormatException(
            'The ${platform.displayName} app has an invalid '
            'CFBundleExecutable.',
          );
        }
        executable = appFile([
          if (isMacos) ...['Contents', 'MacOS'],
          executableName,
        ]);
        requireExecutable(executable);
        final input = executable.openSync();
        try {
          final header = input.readSync(32);
          if (header.length < 32 || !MachO.isMachOBytes(header)) {
            throw const FormatException('The app executable is not Mach-O.');
          }
        } finally {
          input.closeSync();
        }
      case ReleasePlatform.android:
        throw ArgumentError.value(platform, 'platform');
    }

    _readBundledChannel(appFile(_shorebirdYamlPaths[platform]!));
    return executable;
  }

  static String _readBundledChannel(File shorebirdYaml) {
    if (!shorebirdYaml.existsSync()) {
      throw Exception('Unable to find shorebird.yaml');
    }
    const invalidYaml = FormatException(
      'The bundled shorebird.yaml is invalid. Rebuild the release with a '
      'valid configuration.',
    );
    const invalidChannel = FormatException(
      'The bundled shorebird.yaml has an invalid or ambiguous channel. '
      'Rebuild the release with one unquoted top-level channel value, '
      'such as "channel: staging", or omit the field for stable.',
    );
    final bytes = shorebirdYaml.readAsBytesSync();
    final String source;
    try {
      source = utf8.decode(bytes);
    } on FormatException {
      throw invalidYaml;
    }

    // The updater reads physical lines and trims the parts at the first colon.
    // Retain a BOM for that comparison because Dart's UTF-8 decoder drops it.
    final lines = source.split('\n');
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      lines[0] = '\uFEFF${lines.first}';
    }
    String? updaterChannel;
    for (final line in lines) {
      final colon = line.indexOf(':');
      if (colon < 0 ||
          line.substring(0, colon).replaceAll(_updaterYamlTrim, '') !=
              'channel') {
        continue;
      }
      if (updaterChannel != null) throw invalidChannel;
      updaterChannel = line
          .substring(colon + 1)
          .replaceAll(_updaterYamlTrim, '');
    }

    final Object? yaml;
    try {
      yaml = loadYaml(source);
    } on YamlException {
      throw invalidYaml;
    }
    if (yaml is! YamlMap) throw invalidYaml;
    final appId = yaml['app_id'];
    if (appId is! String || appId.isEmpty) throw invalidYaml;

    if (updaterChannel == null && !yaml.containsKey('channel')) {
      return DeploymentTrack.stable.channel;
    }
    final channel = yaml['channel'];
    if (channel is! String ||
        channel != updaterChannel ||
        CommonArguments.nameError(
              label: 'Track name',
              value: channel,
              maxLength: CommonArguments.trackNameMaxLength,
            ) !=
            null) {
      throw invalidChannel;
    }
    return channel;
  }

  // Rust's str::trim uses the Unicode White_Space property.
  static final _updaterYamlTrim = RegExp(
    r'^\p{White_Space}+|\p{White_Space}+$',
    unicode: true,
  );

  /// Logs a failed download of [artifact] and throws [ProcessExit].
  Never reportDownloadFailure(ReleaseArtifact artifact, Object error) {
    logger
      ..err('Failed to download the ${artifact.arch} artifact: $error')
      ..info('Re-run the command to try the download again.');
    throw ProcessExit(ExitCode.software.code);
  }

  /// Starts a process and forwards its stdout/stderr to the logger.
  ///
  /// Returns the process exit code.
  Future<int> startAndForwardOutput(String executable) async {
    final proc = await process.start(executable, []);
    // Use allowMalformed to handle non-UTF8 bytes in process output.
    const decoder = Utf8Decoder(allowMalformed: true);
    proc.stdout.listen((log) => logger.info(decoder.convert(log)));
    proc.stderr.listen((log) => logger.err(decoder.convert(log)));
    return proc.exitCode;
  }
}

/// Given two [Release]s, one with all the platforms, previewable or not,
/// and one with only the previewable platforms, this method will check for
/// platforms that are not previewable.
///
/// If any non-previewable platforms are found, we will:
/// - Warn the user about the platform if that platform is not the one
///    the user specified with `--platform`.
/// - Error out if the user specified a platform that is not previewable.
void assertPreviewableReleases({
  required Release releaseWithAllPlatforms,
  required Release release,
  required ReleasePlatform? targetPlatform,
}) {
  final nonPreviewablePlatforms = releaseWithAllPlatforms.activePlatforms.where(
    (p) => !release.activePlatforms.contains(p),
  );

  for (final platform in nonPreviewablePlatforms) {
    final message =
        '''The ${platform.displayName} artifact for this release is not previewable.''';

    // If the user explicitly specified a platform and it matches a non
    // previewable platform, we early exit to avoid duplicated warnings/errors.
    if (targetPlatform?.name == platform.name) {
      logger
        ..err(message)
        ..info(
          '''iOS releases built with --no-codesign and add-to-app releases (aar, ios-framework) cannot be previewed. Create a new release with ${lightCyan.wrap('shorebird release ${platform.name}')}, or pick another with --release-version.''',
        );
      throw ProcessExit(ExitCode.software.code);
      // We only WARN if the user didn't specify a platform.
    } else if (targetPlatform == null) {
      logger.warn(message);
    }
  }
}
