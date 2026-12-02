import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart' as open_patch;
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/native_selection_archive.dart';
import 'package:shorebird_cli/src/archive_analysis/release_selection_archive.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/build_trace_session.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_bytecode_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_replacement_host.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/code_signer.dart';
import 'package:shorebird_cli/src/commands/release/native_selection_publication.dart';
import 'package:shorebird_cli/src/commands/release/release.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/extensions/string.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/metadata/metadata.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_android_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_documentation.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_cli/src/version.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';

/// A function that resolves a [Releaser] for a given [ReleaseType].
typedef ResolveReleaser = Releaser Function(ReleaseType releaseType);

/// {@template release_command}
/// Creates a new app release for the specified platform(s).
/// {@endtemplate}
class ReleaseCommand extends ShorebirdCommand {
  /// {@macro release_command}
  ReleaseCommand({ResolveReleaser? resolveReleaser}) {
    _resolveReleaser = resolveReleaser ?? getReleaser;
    argParser
      ..addMultiOption(
        CommonArguments.dartDefineArg.name,
        help: CommonArguments.dartDefineArg.description,
      )
      ..addMultiOption(
        CommonArguments.dartDefineFromFileArg.name,
        help: CommonArguments.dartDefineFromFileArg.description,
      )
      ..addMultiOption(
        'target-record',
        splitCommas: false,
        help: 'Expected iOS loader path relative to the app, as PATH=SHA256.',
      )
      ..addOption(
        'target',
        abbr: 't',
        help: 'The main entrypoint file of the application.',
      )
      ..addOption(
        'flavor',
        help: 'The product flavor to use when building the app.',
      )
      ..addOption(
        CommonArguments.buildNameArg.name,
        help: CommonArguments.buildNameArg.description,
        defaultsTo: CommonArguments.buildNameArg.defaultValue,
      )
      ..addOption(
        CommonArguments.buildNumberArg.name,
        help: CommonArguments.buildNumberArg.description,
        defaultsTo: CommonArguments.buildNumberArg.defaultValue,
      )
      ..addFlag(
        'codesign',
        help: 'Codesign the app bundle or XCFrameworks (iOS and macOS only).',
        defaultsTo: true,
      )
      ..addFlag(
        'stage-only',
        negatable: false,
        help:
            'Build, upload and verify native protocol-2 packages '
            'while leaving the platform draft.',
      )
      ..addFlag(
        'dry-run',
        abbr: 'n',
        negatable: false,
        help: 'Validate but do not upload the release.',
      )
      ..addOption(
        CommonArguments.exportOptionsPlistArg.name,
        help: CommonArguments.exportOptionsPlistArg.description,
      )
      ..addOption(
        CommonArguments.exportMethodArg.name,
        allowed: ExportMethod.values.map((e) => e.argName),
        help: CommonArguments.exportMethodArg.description,
        allowedHelp: {
          for (final method in ExportMethod.values)
            method.argName: method.description,
        },
      )
      ..addOption(
        'flutter-version',
        defaultsTo: 'latest',
        help:
            "The toolchain's pinned Flutter revision. "
            'Use "latest" (default) to select it.',
      )
      ..addOption(
        'artifact',
        help:
            '''The type of artifact to generate. Only relevant for Android releases.''',
        allowed: ['aab', 'apk'],
        defaultsTo: 'aab',
        allowedHelp: {
          'aab': 'Android App Bundle',
          'apk': 'Android Package Kit',
        },
      )
      ..addMultiOption(
        'platforms',
        abbr: 'p',
        help: 'The platform(s) to build this release for.',
        allowed: ReleaseType.values.map((e) => e.cliName).toList(),
      )
      ..addFlag(
        'split-per-abi',
        help:
            'Whether to split the APKs per ABIs (Android only). '
            'To learn more, see: https://developer.android.com/studio/build/configure-apk-splits#configure-abi-split',
        hide: true,
        negatable: false,
      )
      ..addFlag(
        CommonArguments.noConfirmArg.name,
        help: CommonArguments.noConfirmArg.description,
        negatable: false,
        hide: true,
      )
      ..addOption(
        'release-version',
        help: '''
The version of the associated release (e.g. "1.0.0"). This should be the version
of the iOS app that is using this module. (aar and ios-framework only)''',
      )
      ..addMultiOption(
        'target-platform',
        help: 'The Android target platform(s) for which the app is compiled.',
        defaultsTo: Arch.values.map((arch) => arch.targetPlatformCliArg),
        allowed: Arch.values.map((arch) => arch.targetPlatformCliArg),
      )
      ..addOption(
        CommonArguments.publicKeyArg.name,
        help: CommonArguments.publicKeyArg.description,
      )
      ..addOption(
        CommonArguments.publicKeyCmd.name,
        help: CommonArguments.publicKeyCmd.description,
      )
      ..addFlag(
        CommonArguments.patchSigningArg.name,
        defaultsTo: true,
        help: CommonArguments.patchSigningArg.description,
      )
      ..addOption(
        CommonArguments.splitDebugInfoArg.name,
        help: CommonArguments.splitDebugInfoArg.description,
      )
      ..addFlag(
        CommonArguments.obfuscateArg.name,
        help: CommonArguments.obfuscateArg.description,
        negatable: false,
      )
      ..addOption(
        CommonArguments.ddMaxBytesArg.name,
        defaultsTo: '10000',
        hide: true,
        help: CommonArguments.ddMaxBytesArg.description,
      )
      ..addOption(
        CommonArguments.aotLinkDdMaxBytesArg.name,
        hide: true,
        help: CommonArguments.aotLinkDdMaxBytesArg.description,
      )
      ..addOption(
        securityProfileOption,
        defaultsTo: SecurityProfile.hardened.value,
        valueHelp: 'hardened|hardened-diversified',
        help:
            'The security profile of this release, fixed for all of its '
            'patches.\n'
            'hardened (default) requires a production hardened Shorebird '
            'toolchain and its pinned Flutter, the Shorebird-managed patch '
            'signing key, and an HTTPS base_url in shorebird.yaml.\n'
            'hardened-diversified is hardened plus Dart bytecode encoded with '
            "the release lineage's diversification profile. It requires a "
            'hardened-diversified toolchain, '
            '$diversificationProfileEnvironmentVariable naming the profile it '
            'was built with, and a bytecode interpreter release (iOS, '
            'iOS framework, or macOS full replacement) with '
            'aot_patch_runtime_mode: dart-bytecode-interpreter.',
      );
  }

  /// The name of the option that selects the release's security profile.
  static const securityProfileOption = 'security-profile';

  late final ResolveReleaser _resolveReleaser;

  @override
  String get description =>
      'Creates a shorebird release for the provided target platforms.';

  @override
  String get name => 'release';

  Set<String> _selectedReleasePlatforms = const {};

  Map<String, String> _deploymentEnvironment(Releaser releaser) =>
      deploymentSignerEnvironment(
        platform.environment,
        platform: releaser.releaseType.releasePlatform.name,
        selectedPlatforms: _selectedReleasePlatforms,
      );

  @override
  Future<int> run() async {
    final releaseTypes = releaseTypesOrUsageError(
      siblingCommand: 'releases',
      versionHint: _versionHint,
    );
    assertHttpsPublicationEndpoints();
    final releasers = releaseTypes.map(_resolveReleaser).toList();
    _selectedReleasePlatforms = {
      for (final type in releaseTypes) type.releasePlatform.name,
    };
    final profiles = <Releaser, BytecodeProfile?>{};
    for (final releaser in releasers) {
      await releaser.assertPreconditions();
      profiles[releaser] = await assertArgsAreValid(releaser);
      assertReleaseRuntimeConfiguration(releaser);
      await _validateFlavors(releaser);
    }
    final securityEnvironment = _productionSecurityEnvironment(
      loadToolchainSecurityOrExit(),
    );
    await _verifyReleaseTrust(securityEnvironment);

    final flutterRevision = shorebirdEnv.flutterRevision;
    for (final releaser in releasers) {
      await _ensureRequestedVersionIsReleasable(
        releaser: releaser,
        flutterRevision: flutterRevision,
      );
    }
    await cache.updateAll();
    final app = await codePushClientWrapper.getApp(appId: appId);
    await _installTargetFlutter(flutterRevision);

    // One Release can carry several platforms, so releases are collected by
    // id: each platform's pass re-fetches the release, and the last fetch is
    // the one whose platform statuses are complete.
    final releases = <int, Release>{};
    for (final releaser in releasers) {
      _configureReleaseBuild(
        {...securityEnvironment, ..._deploymentEnvironment(releaser)},
        profiles[releaser],
      );
      releaser.requireManagedSigning = true;
      final release = await _buildAndPublishRelease(
        releaser: releaser,
        app: app,
        flutterRevision: flutterRevision,
      );
      releases[release.id] = release;
    }

    if (isJsonMode) {
      emitJsonSuccess({
        'app_id': appId,
        'platforms': [
          for (final type in releaseTypes) type.releasePlatform.name,
        ],
        'releases': [for (final release in releases.values) release.toJson()],
      });
    }

    return ExitCode.success.code;
  }

  /// Returns a [Releaser] for the given [ReleaseType].
  @visibleForTesting
  Releaser getReleaser(ReleaseType releaseType) {
    switch (releaseType) {
      case ReleaseType.aar:
        return AarReleaser(argResults: results, flavor: flavor, target: target);
      case ReleaseType.android:
        return AndroidReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.ios:
        return IosReleaser(argResults: results, flavor: flavor, target: target);
      case ReleaseType.iosFramework:
        return IosFrameworkReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.linux:
        return LinuxReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.macos:
        return MacosReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
      case ReleaseType.windows:
        return WindowsReleaser(
          argResults: results,
          flavor: flavor,
          target: target,
        );
    }
  }

  /// The shorebird app ID for the current project.
  String get appId => shorebirdEnv.getShorebirdYaml()!.getAppId(flavor: flavor);

  /// The build flavor, if provided.
  String? get flavor => results.findOption('flavor', argParser: argParser);

  /// `--release-version` is only valid for aar and ios-framework releases;
  /// other platforms take their version from `--build-name` and
  /// `--build-number` (or the pubspec).
  String? _versionHint(String version) {
    final platform = results.rest.first;
    if (platform == ReleaseType.aar.cliName ||
        platform == ReleaseType.iosFramework.cliName) {
      return null;
    }
    final plus = version.indexOf('+');
    if (plus == -1) return 'Did you mean --build-name=$version?';
    return 'Did you mean --build-name=${version.substring(0, plus)} '
        '--build-number=${version.substring(plus + 1)}?';
  }

  /// The target script, if provided.
  late final String? target = resolveTarget();

  /// The flutter version specified.
  String get flutterVersionArg => results['flutter-version'] as String;

  /// The build name specified via `--build-name`.
  String? get buildName =>
      results[CommonArguments.buildNameArg.name] as String?;

  /// The build number specified via `--build-number.
  String? get buildNumber =>
      results[CommonArguments.buildNumberArg.name] as String?;

  /// Exits with [ExitCode.config] if [flavor] doesn't match the project's
  /// flavors for [releaser]'s platform.
  Future<void> _validateFlavors(Releaser releaser) async {
    try {
      await shorebirdValidator.validateFlavors(
        flavorArg: flavor,
        releasePlatform: releaser.releaseType.releasePlatform,
      );
    } on ValidationFailedException catch (e) {
      throw PreconditionFailedExit(e);
    }
  }

  /// Prepares the pinned Flutter cache after admission.
  Future<void> _installTargetFlutter(String targetFlutterRevision) async {
    try {
      await shorebirdFlutter.installRevision(revision: targetFlutterRevision);
    } on Exception catch (error, stackTrace) {
      logger
        ..err('Unable to install Flutter $targetFlutterRevision.\n$error')
        ..detail('$stackTrace');
      throw ProcessExit(ExitCode.software.code);
    }
  }

  /// If a user explicitly specified --build-name (and optionally
  /// --build-number), we ensure that the version is releasable to avoid
  /// unnecessarily waiting for a build.
  Future<void> _ensureRequestedVersionIsReleasable({
    required Releaser releaser,
    required String flutterRevision,
  }) async {
    final version = buildName;
    if (version == null) return;
    await ensureVersionIsReleasable(
      version: buildNumber != null ? '$version+$buildNumber' : version,
      flutterRevision: flutterRevision,
      releasePlatform: releaser.releaseType.releasePlatform,
    );
  }

  /// Builds the release with [flutterRevision] and publishes it.
  Future<Release> _buildAndPublishRelease({
    required Releaser releaser,
    required AppMetadata app,
    required String flutterRevision,
  }) async {
    // Set up build tracing for this platform before any flutter build /
    // aot_tools / gen_snapshot call runs. Version-gated inside
    // prepareBuildTrace — a no-op on older Flutter pins. Finalized at
    // the end of finalizeRelease, after upload, so uploaded metadata
    // reflects the whole command.
    await artifactBuilder.prepareBuildTrace(
      platform: releaser.releaseType.releasePlatform.name,
    );

    final releaseArtifact = await _buildReleaseArtifacts(releaser);
    final releaseVersion = await releaser.getReleaseVersion(
      releaseArtifactRoot: releaseArtifact,
    );

    assertCompiledReleaseVersion(releaser, releaseVersion);

    // Ensure we can create a release from what we've built.
    await ensureVersionIsReleasable(
      version: releaseVersion,
      flutterRevision: flutterRevision,
      releasePlatform: releaser.releaseType.releasePlatform,
    );

    if (results['dry-run'] == true) {
      _exitDryRun(
        releaser: releaser,
        releaseVersion: releaseVersion,
        flutterRevision: flutterRevision,
      );
    }

    await printReleaseSummary(
      app: app,
      releaseVersion: releaseVersion,
      flutterVersion: flutterRevision,
      releasePlatform: releaser.releaseType.releasePlatform,
      signing: releaser.signing,
    );

    final release = await _publishRelease(
      releaser: releaser,
      releaseVersion: releaseVersion,
    );
    return _refreshReleaseForJson(release);
  }

  /// Builds the release artifacts, exiting with [ExitCode.software] if the
  /// build fails.
  Future<FileSystemEntity> _buildReleaseArtifacts(Releaser releaser) async {
    final flutterVersionString = await shorebirdFlutter.getVersionAndRevision();
    logger.info(
      '''Building ${releaser.artifactDisplayName} with Flutter $flutterVersionString''',
    );
    try {
      // Each platform build must produce its own release record.
      final recordDirectory = releaseRecordDirectory;
      if (recordDirectory != null && recordDirectory.existsSync()) {
        recordDirectory.deleteSync(recursive: true);
      }
      final artifact = await releaser.buildReleaseArtifacts();
      // A hardened build must have written its release record; stop before
      // anything is uploaded if it did not.
      _releaseRecord = _hardenedReleaseRecord();
      await _verifyHardenedArtifact(releaser, artifact);
      return artifact;
    } on ArtifactBuildException catch (e) {
      logger.err(e.message);
      if (!e.fixRecommendation.isNullOrEmpty) {
        logger.info(e.fixRecommendation);
      }
      throw ProcessExit(ExitCode.software.code);
    } on ProcessExit {
      // A step before the build (such as fetching the patch signing key)
      // already reported why it stopped, and an ApiErrorExit carries the
      // server's error for --json.
      rethrow;
    } on Exception catch (e) {
      logger.err('Failed to build release artifacts: $e');
      throw ProcessExit(ExitCode.software.code);
    }
  }

  /// Verifies build, component, and distribution artifacts before upload.
  Future<void> _verifyHardenedArtifact(
    Releaser releaser,
    FileSystemEntity artifact,
  ) async {
    final record = _releaseRecord;
    if (record == null) return;
    final type = releaser.releaseType;
    final platform = type.releasePlatform.name;
    final manifests = [
      for (final manifest in record['build_manifests']! as List<Object?>)
        if (manifest case {'manifest_sha256': final String digest}) digest,
    ];
    final targetRecords = <String, String>{};
    if (type == ReleaseType.ios) {
      for (final entry
          in (results['target-record'] as List<String>? ?? const <String>[])) {
        final separator = entry.lastIndexOf('=');
        if (separator <= 0 ||
            targetRecords.containsKey(entry.substring(0, separator))) {
          throw ArtifactBuildException(
            'Expected distinct --target-record=PATH=SHA256 options.',
          );
        }
        targetRecords[entry.substring(0, separator)] = entry.substring(
          separator + 1,
        );
      }
    }
    if (manifests.isEmpty ||
        (targetRecords.isEmpty && manifests.length != 1) ||
        (targetRecords.isNotEmpty &&
            (targetRecords.values.toSet().length != manifests.length ||
                !targetRecords.values.toSet().containsAll(manifests)))) {
      throw ArtifactBuildException(
        'The build must register a manifest for each loader. '
        'For multiple iOS loaders, supply one --target-record=PATH=SHA256 '
        'per loader.',
      );
    }
    final arches = switch (type) {
      ReleaseType.android || ReleaseType.aar => [
        for (final arch in AndroidArch.fromTargetPlatformArgs(
          results['target-platform'] as List<String>,
        ))
          arch.arch,
      ]..sort(),
      ReleaseType.ios || ReleaseType.iosFramework => ['aarch64'],
      _ => <String>[],
    };
    final progress = logger.progress('Verifying the hardened release package');
    Future<void> verify(String path, String stage) async {
      await artifactBuilder.verifyHardenedArtifact(
        artifactPath: path,
        platform: platform,
        stage: stage,
        targetArches: arches,
        recordManifests: targetRecords.isEmpty ? manifests : const [],
        recordTargets: targetRecords,
      );
    }

    try {
      switch (type) {
        case ReleaseType.aar:
          final source = ShorebirdAndroidArtifacts.aarArtifactPath(
            packageName: shorebirdEnv.androidPackageName!,
            buildNumber: results['build-number'] as String,
          );
          final published = p.join(
            artifact.path,
            p.relative(source, from: ShorebirdAndroidArtifacts.aarLibraryPath),
          );
          await verify(published, 'component');
          if (p.normalize(source) != p.normalize(published)) {
            await verify(source, 'component');
          }
        case ReleaseType.iosFramework:
          await verify(artifact.path, 'component');
        case ReleaseType.android:
          await verify(artifact.path, 'build');
          if (results['artifact'] == 'apk') {
            final apk = shorebirdAndroidArtifacts.findApk(
              project: shorebirdEnv.getFlutterProjectRoot()!,
              flavor: results['flavor'] as String?,
            );
            await verify(apk.path, 'final-host');
          }
        case ReleaseType.ios:
          await verify(artifact.path, 'build');
          if (results.appleCodesign) {
            final ipa = artifactManager.getIpa();
            if (ipa == null) {
              throw ArtifactBuildException(
                'The signed iOS distribution IPA is missing.',
              );
            }
            await verify(ipa.path, 'final-host');
          }
        case ReleaseType.macos:
          await verify(
            artifact.path,
            results.appleCodesign ? 'final-host' : 'build',
          );
        case ReleaseType.windows:
          await verify(artifact.path, 'final-host');
        case ReleaseType.linux:
          await verify(artifact.path, 'build');
      }
      progress.complete();
      if (type == ReleaseType.aar || type == ReleaseType.iosFramework) {
        logger.info(
          'Component content verified. Verify the signed consuming app '
          'before distribution.',
        );
      } else if (type == ReleaseType.android) {
        logger.info(
          'App bundle content verified. Verify the APKs signed for Play '
          'distribution.',
        );
      } else if (type == ReleaseType.linux) {
        logger.info(
          'Linux bundle content verified. Installer enrollment is pending.',
        );
      }
    } on ArtifactBuildException {
      progress.fail();
      rethrow;
    }
  }

  /// Reports that a dry run found no issues and exits with success.
  Never _exitDryRun({
    required Releaser releaser,
    required String releaseVersion,
    required String flutterRevision,
  }) {
    if (isJsonMode) {
      emitJsonSuccess({
        'dry_run': true,
        'app_id': appId,
        'platform': releaser.releaseType.releasePlatform.name,
        'release_version': releaseVersion,
        'flutter_revision': flutterRevision,
      });
    } else {
      logger
        ..info('No issues detected.')
        ..info('The server may enforce additional checks.');
    }
    throw ProcessExit(ExitCode.success.code);
  }

  /// Creates or reuses the release for [releaseVersion], uploads its
  /// artifacts, marks it active, and tells the user how to patch it.
  Future<Release> _publishRelease({
    required Releaser releaser,
    required String releaseVersion,
  }) async {
    final release = await getOrCreateRelease(
      version: releaseVersion,
      releasePlatform: releaser.releaseType.releasePlatform,
    );
    await prepareRelease(release: release, releaser: releaser);
    await releaser.uploadReleaseArtifacts(release: release, appId: appId);
    await releaser.uploadSupplementArtifact(
      appId: appId,
      releaseId: release.id,
      releaseVersion: release.version,
    );
    if (release.selectionProtocol == 2) {
      await _registerSelectionScope(release, releaser);
    }
    if (results['stage-only'] != true) {
      await finalizeRelease(release: release, releaser: releaser);
    }

    logger
      ..success('''

✅ ${results['stage-only'] == true ? 'Staged' : 'Published'} Release ${release.version}!''')
      ..info(releaser.postReleaseInstructions);

    printPatchInstructions(
      releaser: releaser,
      releaseVersion: releaseVersion,
      releaseType: releaser.releaseType,
      flavor: flavor,
      target: target,
    );
    return release;
  }

  Future<void> _registerSelectionScope(
    Release release,
    Releaser releaser,
  ) async {
    final client = codePushClientWrapper.codePushClient;
    final platform = releaser.releaseType.releasePlatform;
    if (NativeSelectionArchive.platforms.contains(platform.name)) {
      await NativeSelectionPublication.verify(
        appId: appId,
        release: release,
        platform: platform,
        arches: releaser.nativeSelectionArches,
        expectedNativePatchMaxBytes: shorebirdEnv
            .getShorebirdYaml()
            ?.nativePatchMaxBytes,
        expectedSigningKeyId: releaser.signing?.keyId,
        register: true,
      );
      return;
    }
    final artifacts = await client.getReleaseArtifacts(
      appId: appId,
      releaseId: release.id,
      platform: platform,
    );
    final primary = artifacts.singleWhere(
      (a) =>
          a.arch == (platform == ReleasePlatform.macos ? 'app' : 'xcarchive'),
    );
    final supplement = artifacts.singleWhere(
      (a) => a.arch == releaser.supplementArtifactArch,
    );
    final signing = primary.signing;
    if (signing?.mode != 'managed' ||
        signing?.keyId == null ||
        signing?.keyId != releaser.signing?.keyId ||
        signing?.publicKeyPem == null ||
        supplement.signing != signing) {
      throw const FormatException(
        'Uploaded release artifacts differ from the managed build signing key',
      );
    }
    final expectedPublicKey = codeSigner.base64PublicKeyFromPem(
      signing!.publicKeyPem!,
    );
    final temp = Directory.systemTemp.createTempSync('shorebird-publication-');
    try {
      Future<File> retrieve(ReleaseArtifact artifact) async {
        final file = await artifactManager.downloadPresignedArtifact(
          artifact.url,
          expectedSize: artifact.size,
          outputPath: '${temp.path}/${artifact.id}',
        );
        if (file.lengthSync() != artifact.size ||
            (await sha256.bind(file.openRead()).first).toString() !=
                artifact.hash) {
          throw const FormatException(
            'Uploaded release archive hash/size mismatch',
          );
        }
        return file;
      }

      final packageFile = await retrieve(primary);
      final supplementFile = await retrieve(supplement);
      final scope = ReleaseSelectionArchive.verifyPackage(
        packageFile,
        appId: appId,
        version: release.version,
        platform: platform.name,
        expectedPublicKey: expectedPublicKey,
        arch: releaser.interpreterArchitecture.arch,
      );
      final manifest = ReleaseSelectionArchive.verifySupplement(
        supplementFile,
        scope,
      );
      IosBytecodeBuilder.validateCompiledPolicy(packageFile, manifest);
      await client.registerReleaseSelectionScope(
        appId: appId,
        releaseId: release.id,
        scope: scope,
        releaseArtifactId: primary.id,
        supplementArtifactId: supplement.id,
      );
    } finally {
      temp.deleteSync(recursive: true);
    }
  }

  /// Returns [release] as it is now, for the JSON envelope.
  ///
  /// The Release in hand predates finalizeRelease, so its status for this
  /// platform still reads draft. A caller reading the envelope should see the
  /// release as it is now, which costs one fetch and is only paid when there
  /// is an envelope to fill.
  ///
  /// Best-effort, because by this point the release is published: a refresh
  /// that fails must not turn a run that succeeded into a failed one.
  /// getRelease would do exactly that -- it exits the process, and does it
  /// with a message about publishing patches, which is not what the user just
  /// ran. Falling back to the release in hand costs the envelope a stale
  /// status, no more.
  Future<Release> _refreshReleaseForJson(Release release) async {
    if (!isJsonMode) return release;
    try {
      final refreshed = await codePushClientWrapper.maybeGetRelease(
        appId: appId,
        releaseVersion: release.version,
      );
      return refreshed ?? release;
    } on Exception {
      return release;
    }
  }

  /// Validates arguments that are common to all release types.
  Future<BytecodeProfile?> assertArgsAreValid(Releaser releaser) async {
    assertPublicKeyArgsValid();
    final bytecodeProfile = assertSecurityProfileAdmitted(releaser);

    final protocol = shorebirdEnv.getShorebirdYaml()?.selectionProtocol ?? 1;
    final nativeSelection =
        protocol == 2 &&
        NativeSelectionArchive.platforms.contains(
          releaser.releaseType.releasePlatform.name,
        );
    if (results['stage-only'] == true && (protocol != 2 || !nativeSelection)) {
      usageException('--stage-only requires a native protocol-2 release.');
    }
    final supportedProfile =
        protocol != 2 ||
        (nativeSelection
            ? const <String?>{
                null,
                'native-aot',
              }.contains(shorebirdEnv.getShorebirdYaml()?.aotPatchRuntimeMode)
            : const {
                    ReleaseType.ios,
                    ReleaseType.macos,
                  }.contains(releaser.releaseType) &&
                  shorebirdEnv.getShorebirdYaml()?.aotPatchRuntimeMode ==
                      'dart-bytecode-interpreter');
    if (protocol == 2 && !supportedProfile) {
      usageException(
        'Protocol 2 publication requires a supported runtime profile '
        'with managed signing.',
      );
    }

    final version = await shorebirdFlutter.resolveFlutterVersion(
      shorebirdEnv.flutterRevision,
    );
    final minimumFlutterVersion = releaser.minimumFlutterVersion;
    if (version != null && version < minimumFlutterVersion) {
      logger.err('''
At least Flutter $minimumFlutterVersion is required to release with `${releaser.releaseType.cliName}`.
For more information see: ${supportedFlutterVersionsUrl.toLink()}''');
      throw ProcessExit(ExitCode.usage.code);
    }

    if (releaser.useObfuscation &&
        patchesLinkAgainstRelease(releaser.releaseType.releasePlatform) &&
        version != null &&
        version < minimumObfuscationFlutterVersion) {
      logger.err(
        'Obfuscation on '
        '${releaser.releaseType.releasePlatform.displayName} '
        'requires Flutter $minimumObfuscationFlutterVersion or later '
        '(current: $version).',
      );
      throw ProcessExit(ExitCode.unavailable.code);
    }

    // Ask the releaser to assert its own args are valid.
    await releaser.assertArgsAreValid();
    return bytecodeProfile;
  }

  /// The production profile requested with `--security-profile`.
  SecurityProfile get requestedSecurityProfile {
    final value =
        results[securityProfileOption] as String? ??
        SecurityProfile.hardened.value;
    final profile = SecurityProfile.tryParse(value);
    if (profile == null) {
      usageException(
        '--$securityProfileOption must be hardened or '
        'hardened-diversified, not "$value".',
      );
    }
    return profile;
  }

  /// Release admission for the security profile (docs/HARDENING_CONTRACTS.md
  /// §2). Runs before anything is built, for every platform.
  ///
  /// Every release requires a matching production toolchain, its pinned
  /// Flutter, and the Shorebird-managed key for signed patch-check responses.
  /// The build writes the security declaration using the toolchain's profile
  /// and ID. [releaser] fails closed if the managed key does not resolve.
  ///
  /// A hardened release also has `flutter build` write its release record
  /// (`release-record.v2`: profile, toolchain, release-root and delegations
  /// digests, and every signed build-manifest digest) to
  /// [releaseRecordDirectory]; [finalizeRelease] stores it in the release
  /// metadata (docs/HARDENING_CONTRACTS.md §10). Server-side enforcement of
  /// the record is a later stage.
  @visibleForTesting
  BytecodeProfile? assertSecurityProfileAdmitted(Releaser releaser) {
    final requested = requestedSecurityProfile;
    if (requested == SecurityProfile.legacy) {
      usageException(
        '--$securityProfileOption=legacy is unavailable for production '
        'releases. Omit --$securityProfileOption or select hardened.',
      );
    }
    final toolchain = loadToolchainSecurityOrExit();

    if (toolchain.developmentExceptions) {
      _refuseRelease(
        'This Shorebird toolchain was built with development security '
        'exceptions, so it cannot build releases.',
        hint:
            'Install a production Shorebird toolchain (one whose '
            '${ToolchainSecurity.fileName} sets development_exceptions: '
            'false) and run the release again.',
      );
    }
    if (requested != toolchain.profile) {
      if (toolchain.profile == SecurityProfile.legacy) {
        _refuseRelease(
          '--$securityProfileOption=${requested.value} needs a '
          '${requested.value} Shorebird toolchain, but this toolchain was '
          'not built hardened.',
          hint:
              'Install a production Shorebird toolchain with the '
              '${requested.value} profile and its bundled '
              '${ToolchainSecurity.fileName}.',
        );
      }
      _refuseRelease(
        'This Shorebird toolchain is ${toolchain.profile.value} '
        '(${toolchain.toolchainId}), so it cannot build a ${requested.value} '
        'release.',
        hint:
            'Pass --$securityProfileOption=${toolchain.profile.value}, or use '
            'a ${requested.value} Shorebird toolchain.',
      );
    }

    final development =
        platform.environment[securityDevelopmentExceptionsEnvironmentVariable];
    if (development != null && development != 'false') {
      _refuseRelease(
        'Production releases cannot set '
        '$securityDevelopmentExceptionsEnvironmentVariable to $development.',
        hint: 'Unset $securityDevelopmentExceptionsEnvironmentVariable.',
      );
    }

    if (shorebirdEnv.getShorebirdProjectRoot() case final root?) {
      final file = File(p.join(root.path, 'shorebird.yaml'));
      if (file.existsSync()) {
        final reserved = reservedSecurityKeysIn(file.readAsStringSync());
        if (reserved.isNotEmpty) {
          _refuseRelease(
            'shorebird.yaml must not set ${reserved.join(', ')}: the build '
            'writes ${reserved.length == 1 ? 'it' : 'them'} into the bundled '
            'shorebird.yaml from --$securityProfileOption.',
            hint: 'Remove ${reserved.join(', ')} from shorebird.yaml.',
          );
        }
      }
    }

    if (!results.patchSigningEnabled) {
      usageException(
        'A hardened release only accepts signed patches, so it cannot be '
        'built with --no-${CommonArguments.patchSigningArg.name}. Remove '
        '--no-${CommonArguments.patchSigningArg.name}: hardened releases '
        'embed the Shorebird-managed patch signing key.',
      );
    }
    if (results.wasParsed(CommonArguments.publicKeyArg.name) ||
        results.wasParsed(CommonArguments.publicKeyCmd.name)) {
      usageException(
        'A hardened release uses the Shorebird-managed patch signing key, so '
        'it cannot be combined with --${CommonArguments.publicKeyArg.name} '
        'or --${CommonArguments.publicKeyCmd.name}: with a customer key the '
        'server cannot authenticate patch-check responses, which hardened '
        'requires. Remove --${CommonArguments.publicKeyArg.name} and '
        '--${CommonArguments.publicKeyCmd.name}.',
      );
    }

    // toolchain_id describes only the installed toolchain, so a hardened
    // release must be built with its pinned Flutter.
    final flutterVersion = results['flutter-version'] as String? ?? 'latest';
    if (flutterVersion != 'latest' &&
        flutterVersion != shorebirdEnv.flutterRevision) {
      usageException(
        '--$securityProfileOption=${requested.value} builds with the installed '
        "toolchain's own Flutter (${shorebirdEnv.flutterRevision}), because "
        'its toolchain_id describes only that toolchain. Remove '
        '--flutter-version=$flutterVersion.',
      );
    }
    if (engineConfig.localEngine != null ||
        (platform.environment['FLUTTER_ENGINE']?.isNotEmpty ?? false) ||
        (platform.environment['FLUTTER_PREBUILT_ENGINE_VERSION']?.isNotEmpty ??
            false) ||
        results.rest.any((arg) => arg.startsWith('--local-engine'))) {
      usageException(
        'Production releases use the pinned engine. Remove local engine '
        'options and unset FLUTTER_ENGINE and FLUTTER_PREBUILT_ENGINE_VERSION.',
      );
    }
    final inheritedOverrides = _compilerPolicyOverrides.where(
      platform.environment.containsKey,
    );
    if (inheritedOverrides.isNotEmpty) {
      usageException(
        'Production builds derive their runtime policy from shorebird.yaml '
        'and the release build. Unset ${inheritedOverrides.join(', ')}.',
      );
    }

    if (shorebirdEnv.artifactOrigins.mode == ArtifactOriginMode.legacyMirror) {
      usageException(hardenedLegacyMirrorRefusal);
    }

    final problems = hardenedShorebirdYamlProblems(
      shorebirdEnv.getShorebirdYaml(),
    );
    if (problems.isNotEmpty) {
      _refuseRelease(
        'shorebird.yaml does not meet the hardened profile:\n'
        '${problems.map((problem) => '  - $problem').join('\n')}',
        hint: 'Update shorebird.yaml to meet the hardened profile.',
      );
    }

    final manifestProblems = hardenedBuildManifestProblems(
      {...platform.environment, ..._deploymentEnvironment(releaser)},
      platform: releaser.releaseType.releasePlatform.name,
    );
    if (manifestProblems.isNotEmpty) {
      _refuseRelease(
        'A hardened release cannot sign its build manifest:\n'
        '${manifestProblems.map((problem) => '  - $problem').join('\n')}',
        hint:
            'Use a production release-trust bundle that delegates your '
            "build-manifest signing key under this toolchain's release root.",
      );
    }

    // Contract v3 (P5): bytecode encoded with the lineage's profile exists
    // only for interpreter releases, and the profile must be the one the
    // toolchain was built with.
    BytecodeProfile? bytecodeProfile;
    if (requested == SecurityProfile.hardenedDiversified) {
      if (!_releasesBytecodeInterpreter(releaser)) {
        _refuseRelease(
          '--$securityProfileOption=hardened-diversified diversifies Dart '
          'bytecode, so it needs a bytecode interpreter release; '
          '${releaser.releaseType.releasePlatform.displayName} with this '
          'configuration is not one.',
          hint:
              'Release iOS (or macOS with aot_patch_full_replacement) with '
              'aot_patch_runtime_mode: dart-bytecode-interpreter, or use '
              '--$securityProfileOption=hardened on a hardened toolchain.',
        );
      }
      try {
        bytecodeProfile = BytecodeProfile.forToolchain(
          platform.environment,
          toolchain,
        );
      } on BytecodeProfileException catch (error) {
        _refuseRelease(
          error.message,
          hint:
              'Set $diversificationProfileEnvironmentVariable to the '
              "diversification-profile.json of this release's lineage "
              '(${toolchain.diversificationProfileId}).',
        );
      }
    }

    return bytecodeProfile;
  }

  // Used by patches to reconstruct a release's compiled policy. A new
  // production release must use its own source and generated build inputs.
  static const _compilerPolicyOverrides = [
    'SHOREBIRD_AOT_PATCH_RUNTIME_MODE',
    'SHOREBIRD_AOT_PATCH_APP_BUILD_ID',
    'SHOREBIRD_AOT_PATCH_BASE_FLAVOR_ID',
    'SHOREBIRD_AOT_PATCH_BASE_LICENSE_TYPE',
    'SHOREBIRD_AOT_PATCH_FLAVOR_ID',
    'SHOREBIRD_AOT_PATCH_LICENSE_TYPE',
    'SHOREBIRD_AOT_PATCH_SDK_HASH',
    'SHOREBIRD_AOT_PATCH_BASE_SNAPSHOT_HASH',
    'SHOREBIRD_AOT_PATCH_OBFUSCATION_MAP_HASH',
    'SHOREBIRD_AOT_PATCH_KEY_ID',
    'SHOREBIRD_AOT_BASE_SNAPSHOT_HASH',
    'SHOREBIRD_AOT_REPLACEMENT_BASE',
    'SHOREBIRD_AOT_HOST_ABI',
    'SHOREBIRD_NATIVE_SELECTION_MANIFEST',
    'SHOREBIRD_RELEASE_SCOPE',
    'SHOREBIRD_INTERPRETER_BASE',
  ];

  void _configureReleaseBuild(
    Map<String, String> securityEnvironment,
    BytecodeProfile? bytecodeProfile,
  ) {
    final recordDirectory = Directory(
      p.join(
        shorebirdEnv.getFlutterProjectRoot()?.path ?? Directory.current.path,
        'build',
        'shorebird',
        'release-record',
      ),
    );
    releaseRecordDirectory = recordDirectory;
    artifactBuilder.securityBuildEnvironment = {
      ...securityEnvironment,
      buildManifestRecordDirEnvironmentVariable: recordDirectory.path,
    };
    _diversificationProfileId = bytecodeProfile?.id;
    if (bytecodeProfile != null) {
      artifactBuilder.bytecodeProfile = bytecodeProfile;
    }
  }

  Map<String, String> _productionSecurityEnvironment(
    ToolchainSecurity toolchain,
  ) => {
    // Explicit values also cover variables inherited by Flutter subprocesses.
    securityDevelopmentExceptionsEnvironmentVariable: 'false',
    diversificationProfileIdEnvironmentVariable: '',
    ...toolchain.buildEnvironment,
  };

  Future<void> _verifyReleaseTrust(
    Map<String, String> securityEnvironment,
  ) async {
    const hint =
        'Use the pinned Flutter tool and a current production '
        'release-trust bundle that delegates your build-manifest signing key.';
    final ShorebirdProcessResult result;
    try {
      result = await process.run(
        'flutter',
        ['--no-version-check', 'shorebird-verify-artifact', '--trust-only'],
        environment: {...securityEnvironment},
        runInShell: false,
      );
    } on ProcessException catch (error) {
      _refuseRelease(
        'Could not run the release trust verifier: $error',
        hint: hint,
      );
    }
    if (result.exitCode != ExitCode.success.code) {
      final details = '${result.stderr}'.trim();
      _refuseRelease(
        'Release trust verification failed (exit ${result.exitCode}).'
        '${details.isEmpty ? '' : '\n$details'}',
        hint: hint,
      );
    }
  }

  /// Whether [releaser] builds a Dart bytecode interpreter release: iOS with
  /// the interpreter runtime declared in shorebird.yaml (and not overridden
  /// to another mode), or macOS full replacement.
  bool _releasesBytecodeInterpreter(Releaser releaser) {
    final yaml = shorebirdEnv.getShorebirdYaml();
    if (yaml?.aotPatchRuntimeMode !=
        open_patch.runtimeModeDartBytecodeInterpreter) {
      return false;
    }
    return switch (releaser.releaseType) {
      ReleaseType.ios || ReleaseType.iosFramework =>
        _iosPatchRuntimeMode == open_patch.runtimeModeDartBytecodeInterpreter,
      ReleaseType.macos => yaml?.aotPatchFullReplacement ?? false,
      _ => false,
    };
  }

  /// The diversification profile ID of a hardened-diversified release, which
  /// its release records must carry; null otherwise.
  String? _diversificationProfileId;

  /// Where builds write their release records after security admission.
  @visibleForTesting
  Directory? releaseRecordDirectory;

  Map<String, Object?>? _releaseRecord;

  Never _refuseRelease(String message, {required String hint}) {
    final failure = ValidationFailedException(message: message, hint: hint);
    logger
      ..err(failure.message)
      ..info(hint);
    throw PreconditionFailedExit(failure);
  }

  String get _iosPatchRuntimeMode =>
      shorebirdEnv.getShorebirdYaml()?.aotPatchRuntimeMode ??
      open_patch.runtimeModeDartBytecodeInterpreter;

  /// Ensures the scope sealed before compilation matches the built package.
  @visibleForTesting
  void assertCompiledReleaseVersion(Releaser releaser, String releaseVersion) {
    final configuredBuildId = shorebirdEnv
        .getShorebirdYaml()
        ?.aotPatchAppBuildId;
    if (((shorebirdEnv.getShorebirdYaml()?.selectionProtocol == 2 &&
                NativeSelectionArchive.platforms.contains(
                  releaser.releaseType.releasePlatform.name,
                )) ||
            (const {
                  ReleaseType.ios,
                  ReleaseType.iosFramework,
                  ReleaseType.macos,
                }.contains(releaser.releaseType) &&
                _iosPatchRuntimeMode ==
                    open_patch.runtimeModeDartBytecodeInterpreter)) &&
        configuredBuildId != null &&
        configuredBuildId != releaseVersion) {
      usageException(
        'aot_patch_app_build_id differs from the built release version. '
        'Set it to the exact built version, including its build number.',
      );
    }
  }

  /// Checks the target and runtime settings used by the release build.
  /// Runs before building or creating a release on the server.
  @visibleForTesting
  void assertReleaseRuntimeConfiguration(Releaser releaser) {
    final macos = releaser.releaseType == ReleaseType.macos;
    final yaml = shorebirdEnv.getShorebirdYaml();
    final ios = const {ReleaseType.ios, ReleaseType.iosFramework}.contains(
      releaser.releaseType,
    );
    if (yaml?.selectionProtocol == 2 &&
        (yaml?.aotPatchAppBuildId?.trim().isEmpty ?? true)) {
      usageException(
        'Protocol 2 requires aot_patch_app_build_id equal to the exact '
        'release version, including its build number.',
      );
    }
    if ((yaml?.aotPatchFullReplacement ?? false) && !ios && !macos) {
      usageException(
        'Full replacement requires iOS, iOS framework or macOS. '
        '${releaser.releaseType.cliName} cannot build that runtime profile.',
      );
    }
    final mode = yaml?.aotPatchRuntimeMode;
    final supportedMode = switch (mode) {
      null || open_patch.runtimeModeNativeAot => true,
      open_patch.runtimeModeDartBytecodeInterpreter => ios || macos,
      open_patch.runtimeModeIosAotLink =>
        releaser.releaseType == ReleaseType.ios,
      _ => false,
    };
    if (!supportedMode) {
      usageException(
        '${releaser.releaseType.cliName} cannot build aot_patch_runtime_mode '
        '$mode. Set a supported runtime profile in shorebird.yaml.',
      );
    }
    if (ios) {
      final runtimeOverride = platform
          .environment['SHOREBIRD_IOS_PATCH_RUNTIME_MODE']
          ?.trim();
      if (runtimeOverride != null &&
          runtimeOverride.isNotEmpty &&
          runtimeOverride != yaml?.aotPatchRuntimeMode) {
        usageException(
          'SHOREBIRD_IOS_PATCH_RUNTIME_MODE differs from '
          'aot_patch_runtime_mode in shorebird.yaml. Unset the override '
          'and select the release runtime in shorebird.yaml.',
        );
      }
      final nativeOptIn =
          platform.environment['SHOREBIRD_IOS_NATIVE_AOT_PATCH'];
      if (const {'1', 'true', 'yes'}.contains(nativeOptIn) &&
          mode != open_patch.runtimeModeNativeAot) {
        usageException(
          'Unset SHOREBIRD_IOS_NATIVE_AOT_PATCH and select the release '
          'runtime in shorebird.yaml.',
        );
      }
    }
    if (macos &&
        ((yaml?.aotPatchFullReplacement ?? false) ||
            yaml?.aotPatchRuntimeMode ==
                open_patch.runtimeModeDartBytecodeInterpreter)) {
      if (!(yaml?.aotPatchFullReplacement ?? false) ||
          (yaml?.aotPatchStructuralUpdates ?? false) ||
          yaml?.aotPatchRuntimeMode !=
              open_patch.runtimeModeDartBytecodeInterpreter) {
        usageException(
          'macOS interpreter releases require full replacement without '
          'additive or body-only profiles.',
        );
      }
      try {
        validateMacosFullReplacementBuildArgs(results.forwardedArgs);
      } on ArtifactBuildException catch (error) {
        usageException(error.message);
      }
    }
    final interpreter =
        ios &&
            _iosPatchRuntimeMode ==
                open_patch.runtimeModeDartBytecodeInterpreter ||
        macos &&
            yaml?.aotPatchRuntimeMode ==
                open_patch.runtimeModeDartBytecodeInterpreter;
    if (!interpreter) return;
    final platformName = macos ? 'macOS' : 'iOS';
    if (releaser.useObfuscation) {
      usageException(
        '$platformName interpreter releases require stable Dart symbol names. '
        'Remove --obfuscate; obfuscated baselines cannot receive interpreter '
        'body patches.',
      );
    }
    final required = <String, String?>{
      'aot_patch_runtime_mode': yaml?.aotPatchRuntimeMode,
      'aot_patch_base_flavor_id': yaml?.aotPatchBaseFlavorId,
      'aot_patch_base_license_type': yaml?.aotPatchBaseLicenseType,
      'aot_patch_key_id': yaml?.aotPatchKeyId,
    };
    final missing = required.entries
        .where((entry) => entry.value == null || entry.value!.trim().isEmpty)
        .map((entry) => entry.key)
        .toList();
    if (missing.isNotEmpty) {
      usageException(
        'Missing $platformName interpreter baseline policy in shorebird.yaml: '
        '${missing.join(', ')}. Set aot_patch_runtime_mode to '
        'dart-bytecode-interpreter. The SDK id and baseline bytecode hash '
        'are derived during the release build. App id and release build '
        'version are resolved from the build automatically.',
      );
    }
    if (yaml!.aotPatchRuntimeMode !=
        open_patch.runtimeModeDartBytecodeInterpreter) {
      usageException(
        'Set aot_patch_runtime_mode: dart-bytecode-interpreter in '
        'shorebird.yaml so the release embeds its interpreter baseline policy.',
      );
    }
    if (yaml.aotPatchBaseSnapshotHash != null &&
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(yaml.aotPatchBaseSnapshotHash!)) {
      usageException(
        'aot_patch_base_snapshot_hash must be the lowercase SHA-256 hash '
        'of the baseline Dart bytecode (64 hexadecimal characters).',
      );
    }
  }

  /// Asserts that a release with version [version] can be released using
  /// flutter revision [flutterRevision]. If a release has already been
  /// published with the given [version] for the platform [releasePlatform], or
  /// if a release already exists with [version] but was compiled with a
  /// different Flutter revision, an error will be thrown.
  Future<void> ensureVersionIsReleasable({
    required String version,
    required String flutterRevision,
    required ReleasePlatform releasePlatform,
  }) async {
    final existingRelease = await codePushClientWrapper.maybeGetRelease(
      appId: appId,
      releaseVersion: version,
    );

    if (existingRelease != null) {
      codePushClientWrapper.ensureReleaseIsNotActive(
        release: existingRelease,
        platform: releasePlatform,
      );

      // All artifacts associated with a given release must be built
      // with the same Flutter revision.
      if (existingRelease.flutterRevision != flutterRevision) {
        final flutterVersion = await shorebirdFlutter.getVersionForRevision(
          flutterRevision: flutterRevision,
        );

        final formattedCurrentReleaseVersion = shorebirdFlutter.formatVersion(
          revision: flutterRevision,
          version: flutterVersion,
        );

        final formattedExistingReleaseVersion = shorebirdFlutter.formatVersion(
          revision: existingRelease.flutterRevision,
          version: existingRelease.flutterVersion,
        );

        logger
          ..err('''
${styleBold.wrap(lightRed.wrap('A release with version $version already exists but was built using a different Flutter revision.'))}
''')
          ..info(
            '''

  Existing release built with: ${lightCyan.wrap(formattedExistingReleaseVersion)}
  Current release built with: ${lightCyan.wrap(formattedCurrentReleaseVersion)}

${styleBold.wrap(lightRed.wrap('All platforms for a given release must be built using the same Flutter revision.'))}

To resolve this issue, you can:
  * Use the production toolchain pinned to ${lightCyan.wrap(existingRelease.flutterRevision)}.
  * Bump the release version and build with the current toolchain.''',
          );
        throw ProcessExit(ExitCode.software.code);
      }
    }
  }

  /// Prints a summary of the release to be created.
  Future<void> printReleaseSummary({
    required AppMetadata app,
    required String releaseVersion,
    required String flutterVersion,
    required ReleasePlatform releasePlatform,
    ArtifactSigningRequest? signing,
  }) async {
    final flutterVersionString = await shorebirdFlutter.getVersionAndRevision();
    // TODO(bryanoltman): include archs in the summary for android
    // (and other platforms?)
    final summary = [
      '''📱 App: ${lightCyan.wrap(app.displayName)} ${lightCyan.wrap('(${app.appId})')}''',
      if (flavor != null) '🍧 Flavor: ${lightCyan.wrap(flavor)}',
      '📦 Release Version: ${lightCyan.wrap(releaseVersion)}',
      '🕹️  Platform: ${lightCyan.wrap(releasePlatform.name)}',
      '🐦 Flutter Version: ${lightCyan.wrap(flutterVersionString)}',
      if (signing?.mode == ReleaseSigningMode.managed)
        '🔏 Patch Signing: ${lightCyan.wrap('Shorebird-managed key')}'
      else if (signing?.mode == ReleaseSigningMode.customer)
        '🔏 Patch Signing: ${lightCyan.wrap('your key')}'
      else if (signing?.mode == ReleaseSigningMode.unsigned)
        '🔏 Patch Signing: ${yellow.wrap('off')}',
    ];

    logger.info('''

${styleBold.wrap(lightGreen.wrap('🚀 Ready to create a new release!'))}

${summary.join('\n')}
''');
  }

  /// Fetches the release with version [version] from the server or creates a
  /// new release if none exists.
  Future<Release> getOrCreateRelease({
    required String version,
    required ReleasePlatform releasePlatform,
  }) async {
    final protocol = shorebirdEnv.getShorebirdYaml()?.selectionProtocol ?? 1;
    final existing = await codePushClientWrapper.maybeGetRelease(
      appId: appId,
      releaseVersion: version,
    );
    if (existing != null) {
      if (existing.selectionProtocol != protocol) {
        usageException(
          'selection_protocol differs from the immutable release. '
          'Use a new release version.',
        );
      }
      return existing;
    }
    return codePushClientWrapper.createRelease(
      appId: appId,
      version: version,
      flutterRevision: shorebirdEnv.flutterRevision,
      platform: releasePlatform,
      selectionProtocol: protocol == 2 ? 2 : null,
    );
  }

  /// Prepares the release by updating the release status to draft.
  Future<void> prepareRelease({
    required Release release,
    required Releaser releaser,
  }) async {
    if (release.selectionProtocol == 2 &&
        release.platforms[releaser.releaseType.releasePlatform]?.status !=
            null &&
        release.platforms[releaser.releaseType.releasePlatform]?.status !=
            ReleaseStatus.draft) {
      usageException(
        'A published protocol-2 platform cannot be rebuilt or drafted. '
        'Use a new version.',
      );
    }
    await codePushClientWrapper.updateReleaseStatus(
      appId: appId,
      releaseId: release.id,
      platform: releaser.releaseType.releasePlatform,
      status: ReleaseStatus.draft,
    );
  }

  /// Finalizes the release by updating the status to active.
  Future<void> finalizeRelease({
    required Release release,
    required Releaser releaser,
  }) async {
    // Write the build-trace summary now, after the release artifact has been
    // uploaded, so aggregate timings reflect the full command. No-op when
    // tracing wasn't set up (older Flutter pin).
    artifactBuilder.writeBuildTraceSummary();

    final hasPublicKey =
        results.wasParsed(CommonArguments.publicKeyArg.name) ||
        results.wasParsed(CommonArguments.publicKeyCmd.name);
    final baseMetadata = UpdateReleaseMetadata(
      releasePlatform: releaser.releaseType.releasePlatform,
      flutterVersionOverride: flutterVersionArg,
      includesPublicKey: hasPublicKey,
      environment: BuildEnvironmentMetadata(
        flutterRevision: shorebirdEnv.flutterRevision,
        operatingSystem: platform.operatingSystem,
        operatingSystemVersion: platform.operatingSystemVersion,
        shorebirdVersion: packageVersion,
        shorebirdYaml: shorebirdEnv.getShorebirdYaml()!,
        usesShorebirdCodePushPackage: shorebirdEnv.usesShorebirdCodePushPackage,
      ),
      // Attach the build-trace summary if the build produced one.
      // Null for older Flutter pins without the --shorebird-trace flag
      // or when trace parsing failed; uploader sends null-as-omitted.
      buildTraceSummary: buildTraceSession.summary?.toJson(),
      securityRecord: _releaseRecord ?? _hardenedReleaseRecord(),
    );
    final updatedMetadata = await releaser.updatedReleaseMetadata(baseMetadata);
    await codePushClientWrapper.updateReleaseStatus(
      appId: appId,
      releaseId: release.id,
      platform: releaser.releaseType.releasePlatform,
      status: ReleaseStatus.active,
      selectionArches: release.selectionProtocol == 2
          ? (releaser.nativeSelectionArches.isEmpty
                ? [releaser.interpreterArchitecture.arch]
                : releaser.nativeSelectionArches)
          : null,
      metadata: updatedMetadata.toJson(),
    );
  }

  /// The merged release record of a hardened release (null for legacy). A
  /// hardened build that wrote none, or inconsistent ones, stops the release
  /// before it becomes active.
  Map<String, Object?>? _hardenedReleaseRecord() {
    final directory = releaseRecordDirectory;
    if (directory == null) return null;
    try {
      return readReleaseRecord(
        directory,
        diversificationProfileId: _diversificationProfileId,
      );
    } on ReleaseRecordException catch (error) {
      _refuseRelease(
        error.message,
        hint:
            'Rebuild with a contract v2 Flutter toolchain; the release stays '
            'a draft until its record is stored.',
      );
    }
  }

  /// Instructions explaining how to patch the release that was just created.
  void printPatchInstructions({
    required Releaser releaser,
    required String releaseVersion,
    required ReleaseType releaseType,
    String? flavor,
    String? target,
  }) {
    final baseCommand = [
      'shorebird patch',
      '--platforms=${releaseType.cliName}',
      if (flavor != null) '--flavor=$flavor',
      if (target != null) '--target=$target',
    ].join(' ');
    logger.info(
      '''To create a patch for this release, run ${lightCyan.wrap('$baseCommand --release-version=$releaseVersion')}''',
    );
  }
}
