import 'dart:async';
import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart' as open_patch;
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/native_selection_archive.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/build_trace_session.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_replacement_host.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/build_history.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/command_error.dart';
import 'package:shorebird_cli/src/commands/build_preconditions.dart';
import 'package:shorebird_cli/src/commands/release/release.dart';
import 'package:shorebird_cli/src/commands/release/release_patch_groups.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/extensions/string.dart';
import 'package:shorebird_cli/src/flutter_build_options.dart';
import 'package:shorebird_cli/src/flutter_pin.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/metadata/metadata.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_build_check.dart';
import 'package:shorebird_cli/src/release_manifest.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_cli/src/selection_v3/update_service_trust.dart';
import 'package:shorebird_cli/src/shorebird_android_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_cli/src/shorebird_documentation.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/split_debug_info.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_cli/src/version.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';

/// A function that resolves a [Releaser] for a given [ReleaseType].
typedef ResolveReleaser = Releaser Function(ReleaseType releaseType);

/// {@template release_command}
/// Creates a new app release for the specified platform(s).
/// {@endtemplate}
class ReleaseCommand extends ShorebirdCommand with ReleasePatchGroups {
  /// {@macro release_command}
  ReleaseCommand({ResolveReleaser? resolveReleaser}) {
    _resolveReleaser = resolveReleaser ?? getReleaser;
    addPatchGroupOption();
    argParser
      ..addMultiOption(
        CommonArguments.dartDefineArg.name,
        abbr: 'D',
        splitCommas: false,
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
        help: 'Sign the iOS or macOS app bundle or iOS XCFrameworks.',
        defaultsTo: true,
      )
      ..addFlag(
        'stage-only',
        negatable: false,
        help:
            'Build and upload verified packages '
            'while leaving the platform draft.',
      )
      ..addMultiOption(
        'final-host',
        splitCommas: false,
        help: 'The finished distribution at PLATFORM[/ARCH]=PATH.',
      )
      ..addOption(
        'authority-work-dir',
        help: 'Directory for offline authority approval files.',
      )
      ..addOption(
        'authority-envelope',
        help: 'Previously prepared offline authority envelope.',
      )
      ..addFlag(
        'dry-run',
        abbr: 'n',
        negatable: false,
        help: 'Validate but do not upload the release.',
      )
      ..addFlag(
        'upload',
        defaultsTo: true,
        help:
            'Upload verified artifacts to Shorebird by default. '
            'Advanced: --no-upload writes a local build manifest for '
            'inspection. Use --stage-only to upload a draft for approval.',
      )
      ..addOption(
        'upload-from',
        hide: true,
      )
      ..addOption(
        'export-dir',
        valueHelp: 'dir',
        help:
            'With --no-upload, copy the build and its manifest into a new '
            'or empty directory for inspection.',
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
            'Override flutter_version in shorebird.yaml. Use "latest" or '
            'the installed toolchain’s exact Flutter revision.',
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
        help:
            '''
The version of this module build (e.g. "$releaseVersionExample"), a new one
for each build you release. Required for aar and ios-framework only.
Flutter $minimumModuleReleaseVersionFlutterVersion and later build it into the module, so its patches
reach every app that embeds it, whatever that app's version. With an earlier
Flutter, it must equal the version of the app that embeds the module.''',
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
            'toolchain and its pinned Flutter, delegated signing keys, '
            'and an HTTPS base_url in shorebird.yaml.\n'
            'hardened-diversified is hardened plus Dart bytecode encoded with '
            "the release lineage's diversification profile. It requires a "
            'hardened-diversified toolchain, '
            '$diversificationProfileEnvironmentVariable naming the profile it '
            'was built with, and a bytecode interpreter release (iOS, '
            'iOS framework, or macOS full replacement) with '
            'aot_patch_runtime_mode: dart-bytecode-interpreter.',
      )
      ..addFlutterBuildOptions();
  }

  /// The name of the option that selects the release's security profile.
  static const securityProfileOption = 'security-profile';

  late final ResolveReleaser _resolveReleaser;

  // Install the pinned Flutter after every selected platform passes admission.
  @override
  bool get usesPinnedFlutter => false;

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
  String get usageFooter => flutterBuildOptionsUsage('release');

  @override
  Future<int> run() async {
    if (results.option('upload-from') != null) {
      usageException(
        'Protocol 3 cannot authenticate a local --upload-from manifest. '
        'Build with --stage-only, then use shorebird release-finalize '
        'with the signed distribution.',
      );
    }

    final groups = patchGroups;
    if (groups.isNotEmpty && !upload) {
      usageException('--patch-group requires publishing the release.');
    }
    if (groups.isNotEmpty && results['stage-only'] == true) {
      usageException(
        'A staged release has no patch groups yet. Pass --patch-group to '
        'shorebird release-finalize when you activate the draft.',
      );
    }
    _assertExportDirIsValid();

    final releaseTypes = releaseTypesOrUsageError(
      siblingCommand: 'releases',
      versionHint: _versionHint,
    );
    if (exportDir != null && releaseTypes.length > 1) {
      usageException(
        '--export-dir exports one platform at a time: build each platform '
        'with its own --export-dir.',
      );
    }

    assertHttpsPublicationEndpoints();
    assertV3SourceUpdateServiceTrust(
      loadToolchain: loadToolchainSecurityOrExit,
    );
    _requireProtocol3();
    final byType = {
      for (final type in releaseTypes) type: _resolveReleaser(type),
    };
    final releasers = byType.values;
    _selectedReleasePlatforms = {
      for (final type in releaseTypes) type.releasePlatform.name,
    };
    final profiles = <Releaser, BytecodeProfile?>{};
    await checkEveryPlatform(releaseTypes, (type) async {
      final releaser = byType[type]!..publicationSelectionProtocol = 3;
      await releaser.assertPreconditions();
      profiles[releaser] = await assertArgsAreValid(releaser);
      _assertProtocol3Runtime(releaser);
      assertReleaseRuntimeConfiguration(releaser);
      await assertFlavorIsValid(flavor: flavor, releaseType: type);
    });
    if (shorebirdEnv.getShorebirdYaml()?.aotPatchAppBuildId?.trim().isEmpty ??
        true) {
      usageException(
        'Protocol 3 requires aot_patch_app_build_id equal to the exact '
        'release version, including its build number.',
      );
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

    // One Release can carry several platforms, so releases are collected by
    // id: each platform's pass re-fetches the release, and the last fetch is
    // the one whose platform statuses are complete.
    final releases = <int, Release>{};
    final manifests = <ReleaseManifest>[];
    for (final releaser in releasers) {
      _configureReleaseBuild(
        {...securityEnvironment, ..._deploymentEnvironment(releaser)},
        profiles[releaser],
      );
      _releaseRecord = null;
      releaser
        ..crashReportingEnabled = app.crashReportingEnabled
        ..keepsSymbolIndexes = !upload;
      final run = _buildRun =
          buildHistory.start(
              command: BuildRunCommand.release,
              platform: releaser.releaseType.releasePlatform,
              dryRun: results['dry-run'] == true,
            )
            ..appId = appId
            ..buildFlags = buildHistory.buildFlags(results, target: target);
      _buildCheck = null;
      try {
        final manifest = await buildHistory.record(
          run,
          () async {
            await _installTargetFlutter(releaser);
            final manifest = await _buildRelease(
              releaser: releaser,
              flutterRevision: flutterRevision,
            );
            if (upload) {
              await checkBuiltRelease(manifest);
              final release = await _publishRelease(
                manifest,
                app: app,
                releaser: releaser,
              );
              releases[release.id] = release;
            }
            return manifest;
          },
          metadata: () async =>
              _runMetadata((await _releaseMetadata(releaser)).toJson()),
        );
        if (!upload) {
          final recorded = _writeManifest(manifest, run);
          manifests.add(recorded);
          logger.success(
            'Built ${recorded.releaseVersion} for '
            '${recorded.platform.displayName}. '
            'Local manifest: ${shellQuote(p.relative(recorded.file.path))}',
          );
        }
      } finally {
        releaser.deleteTempSplitDebugInfoDirectory();
      }
    }

    if (isJsonMode) {
      emitJsonSuccess({
        'app_id': appId,
        'platforms': [
          for (final type in releaseTypes) type.releasePlatform.name,
        ],
        if (upload)
          'releases': [for (final release in releases.values) release.toJson()]
        else
          'manifests': [
            for (final manifest in manifests)
              {
                'platform': manifest.platform.name,
                'release_type': manifest.releaseType.cliName,
                'release_version': manifest.releaseVersion,
                'path': manifest.file.path,
                'files_to_sign': manifest.relativeFilesToSign,
              },
          ],
      });
    }
    return ExitCode.success.code;
  }

  /// The directory `--export-dir` names, if any.
  String? get exportDir => results.option('export-dir');

  /// Refuses `--export-dir` without `--no-upload`, and a directory that
  /// isn't new or empty: the export would mix with what is there.
  void _assertExportDirIsValid() {
    final dir = exportDir;
    if (dir == null) return;
    if (upload) {
      usageException(
        '--export-dir needs --no-upload to export the build for inspection.',
      );
    }
    switch (FileSystemEntity.typeSync(dir)) {
      case FileSystemEntityType.notFound:
        return;
      case FileSystemEntityType.directory:
        if (Directory(dir).listSync().isEmpty) return;
        usageException(
          '--export-dir $dir is not empty. Pass a new or empty directory.',
        );
      case FileSystemEntityType.file:
      case FileSystemEntityType.link:
      case FileSystemEntityType.pipe:
      case FileSystemEntityType.unixDomainSock:
        usageException('--export-dir $dir is not a directory.');
    }
  }

  /// The build history record of the platform being released, if [run] is
  /// releasing.
  BuildRun? _buildRun;

  /// What [checkBuiltRelease] found for the platform being released, for
  /// its build history record: `{"result": "passed"}`, or `{"result":
  /// "warned", "check": "engine"}` naming the check (see
  /// [ReleaseBuildCheckKind]). Null until it has run.
  Json? _buildCheck;

  /// [metadata], the release's, with what the build check found, for the
  /// build history record only.
  Json _runMetadata(Json metadata) => {
    ...metadata,
    'build_check': ?_buildCheck,
  };

  ReleaseManifest _writeManifest(ReleaseManifest manifest, BuildRun run) {
    final recorded = manifest.withBuildRunId(run.recordedId);
    _warnAboutReplacedManifests(recorded);
    try {
      recorded.write();
    } on Exception catch (error) {
      throw CommandError(
        message: 'Could not write the release manifest: $error',
        exitCode: ExitCode.software,
      );
    }
    final dir = exportDir;
    if (dir == null) return recorded;
    final progress = logger.progress('Exporting the build to $dir');
    try {
      final exported = recorded.exportTo(Directory(dir));
      progress.complete();
      return exported;
    } on FileSystemException catch (error) {
      progress.fail();
      // It was new or empty: leave it so, so the export can be retried.
      final directory = Directory(dir);
      if (directory.existsSync()) {
        for (final entity in directory.listSync(followLinks: false)) {
          entity.deleteSync(recursive: true);
        }
      }
      throw CommandError(
        message: 'Could not export the build to $dir: $error',
        exitCode: ExitCode.ioError,
      );
    }
  }

  /// Warns when the build [manifest] describes replaced files that another
  /// manifest under `build/shorebird/` lists (an earlier `--no-upload` of
  /// another flavor or architecture, which shares the supplement, the symbol
  /// indexes and often the build's own output): that manifest can no longer
  /// be published.
  void _warnAboutReplacedManifests(ReleaseManifest manifest) {
    final directory = manifest.file.parent;
    if (!directory.existsSync()) return;
    final shared = {
      for (final artifact in manifest.artifacts) artifact.path,
      ?manifest.supplement?.path,
      for (final symbols in manifest.symbols) symbols.path,
    };
    final replaced = <String>[];
    for (final other in directory.listSync().whereType<File>().where(
      (file) => p.extension(file.path) == '.json',
    )) {
      if (p.equals(other.path, manifest.file.path)) continue;
      final ReleaseManifest earlier;
      try {
        earlier = ReleaseManifest.read(other);
      } on ReleaseManifestException {
        continue;
      }
      final listed = {
        for (final artifact in earlier.artifacts) artifact.path,
        ?earlier.supplement?.path,
        for (final symbols in earlier.symbols) symbols.path,
      };
      if (listed.any(shared.contains)) replaced.add(p.relative(other.path));
    }
    if (replaced.isEmpty) return;
    final one = replaced.length == 1;
    logger.warn(
      'This build replaced files that '
      '${one ? 'an earlier build lists' : 'earlier builds list'}, so '
      '${one ? 'it' : 'they'} can no longer be published:\n'
      '${replaced.map((path) => '  $path').join('\n')}\n'
      'Build and publish one release at a time.',
    );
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

  /// The requested version, before resolving it against this toolchain.
  String get flutterVersionArg =>
      _projectFlutterPin?.value ??
      (results['flutter-version'] as String? ?? 'latest');

  late final FlutterPin? _projectFlutterPin = _readProjectFlutterPin();

  FlutterPin? _readProjectFlutterPin() {
    if (results.wasParsed('flutter-version')) return null;
    try {
      return findFlutterPin(
        cwd: shorebirdEnv.getFlutterProjectRoot() ?? Directory.current,
      );
    } on FlutterPinFormatException catch (error) {
      usageException(error.message);
    } on FileSystemException catch (error) {
      usageException("Couldn't read ${error.path ?? 'shorebird.yaml'}.");
    }
  }

  void _validateProjectFlutterPin(FlutterPin pin) {
    if (pin.formatError case final error?) {
      usageException('$error (${pin.sourceDescription})');
    }
    if (pin.value == shorebirdEnv.flutterRevision) return;
    // Only the protected installation's revision-bound metadata can
    // establish a version match. Never fetch or install a different SDK.
    if (pin.value.contains('.')) {
      final installed = shorebirdEnv.installedFlutterVersion;
      if (pin.isPrefix
          ? pin.newestIn([installed]) != null
          : installed == pin.value) {
        return;
      }
    }
    usageException(
      '$flutterVersionKey in ${pin.origin} requests Flutter ${pin.value}, '
      'which does not match the installed toolchain '
      '(${shorebirdEnv.flutterRevision}). Install a matching toolchain or '
      'use --flutter-version=latest to select the installed one.',
    );
  }

  /// Whether to publish the release once it is built (false with
  /// `--no-upload`).
  bool get upload => results['upload'] != false;

  /// The build name specified via `--build-name`.
  String? get buildName =>
      results[CommonArguments.buildNameArg.name] as String?;

  /// The build number specified via `--build-number.
  String? get buildNumber =>
      results[CommonArguments.buildNumberArg.name] as String?;

  Future<void> _installTargetFlutter(Releaser releaser) async {
    final targetFlutterRevision = shorebirdEnv.flutterRevision;
    try {
      await shorebirdFlutter.installRevisionForBuild(
        revision: targetFlutterRevision,
        releaseType: releaser.releaseType,
      );
    } on CommandError {
      rethrow;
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
      releaser: releaser,
    );
  }

  /// Builds the release with [flutterRevision] and returns its manifest.
  /// Runs with [shorebirdEnv] scoped to [flutterRevision].
  Future<ReleaseManifest> _buildRelease({
    required Releaser releaser,
    required String flutterRevision,
  }) async {
    // Set up build tracing for this platform before any flutter build /
    // aot_tools / gen_snapshot call runs. On older Flutter pins only
    // shorebird_cli's own spans are traced. Finalized when the
    // release is activated, so it covers the upload, or, with --no-upload,
    // when the manifest's metadata is written, so it covers the build.
    await artifactBuilder.prepareBuildTrace(
      platform: releaser.releaseType.releasePlatform.name,
    );

    final releaseArtifact = await _buildReleaseArtifacts(releaser);
    final releaseVersion = await releaser.getReleaseVersion(
      releaseArtifactRoot: releaseArtifact,
    );
    assertCompiledReleaseVersion(releaser, releaseVersion);
    _warnIfVersionNameIsEmpty(releaseVersion);

    // Ensure we can create a release from what we've built.
    await ensureVersionIsReleasable(
      version: releaseVersion,
      flutterRevision: flutterRevision,
      releaser: releaser,
    );

    if (results['dry-run'] == true) {
      _exitDryRun(
        releaser: releaser,
        releaseVersion: releaseVersion,
        flutterRevision: flutterRevision,
      );
    }

    return _describeRelease(
      releaser: releaser,
      releaseVersion: releaseVersion,
      flutterRevision: flutterRevision,
    );
  }

  /// Warns when [releaseVersion] has a build number but no version name
  /// (e.g. `+4280`), which happens when the app is built with an empty
  /// versionName or CFBundleShortVersionString. Such a release works and can
  /// be patched, but it has no readable version and won't line up with the
  /// same build on other platforms.
  void _warnIfVersionNameIsEmpty(String releaseVersion) {
    if (!releaseVersion.trim().startsWith('+')) return;
    logger.warn(
      'The release version "$releaseVersion" has a build number but no '
      "version name, so it has no readable version and won't match the same "
      'build on other platforms. It still works and can be patched.\n'
      'Check that --build-name, if passed, is not empty (e.g. an unset CI '
      'variable), and that versionName in android/app/build.gradle (or '
      'build.gradle.kts) or CFBundleShortVersionString in Info.plist is not '
      'set from something empty.',
    );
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
      _buildRun?.failWith(BuildRunFailureReason.buildFailed);
      throw CommandError(
        message: e.message,
        hint: e.fixRecommendation.isNullOrEmpty ? null : e.fixRecommendation,
        exitCode: ExitCode.software,
      );
    } on ProcessExit {
      // A step before the build (such as fetching the patch signing key)
      // already reported why it stopped, and an ApiErrorExit carries the
      // server's error for --json.
      rethrow;
    } on Exception catch (e) {
      _buildRun?.failWith(BuildRunFailureReason.buildFailed);
      throw CommandError(
        message: 'Failed to build release artifacts: $e',
        exitCode: ExitCode.software,
      );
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
        aotLinkBase: stage == 'final-host' && releaser is IosReleaser
            ? releaser.aotLinkBase
            : null,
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
            _builtFinalHosts[platform] = apk.absolute.path;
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
            _builtFinalHosts[platform] = ipa.absolute.path;
          }
        case ReleaseType.macos:
          await verify(
            artifact.path,
            results.appleCodesign ? 'final-host' : 'build',
          );
          if (results.appleCodesign) {
            _builtFinalHosts[platform] = artifact.absolute.path;
          }
        case ReleaseType.windows:
          await verify(artifact.path, 'final-host');
          _builtFinalHosts[platform] = artifact.absolute.path;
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

  /// Returns the manifest of the release [releaser] built, not yet written:
  /// Local exports also record hashes of the compiled code, supplement and
  /// symbol indexes. They cannot authorize a protocol 3 upload.
  Future<ReleaseManifest> _describeRelease({
    required Releaser releaser,
    required String releaseVersion,
    required String flutterRevision,
  }) async {
    final artifacts = await releaser.releaseArtifactSources();
    // Assembling the supplement extracts the symbol indexes, if the app has
    // crash reporting on.
    final supplement = releaser.supplementArtifactSource();
    final symbols = [
      for (final MapEntry(key: arch, value: index)
          in releaser.symbolIndexes.entries)
        if (upload)
          (arch: arch.arch, path: index.absolute.path, sha256: null)
        else
          await _keepSymbolIndex(
            arch,
            index,
            projectRoot: releaser.projectRoot,
          ),
    ];
    final file = ReleaseManifest.fileFor(
      projectRoot: releaser.projectRoot,
      releaseType: releaser.releaseType,
      suffix: releaser.manifestNameSuffix,
      flavor: flavor,
    );
    final flutterVersion = await shorebirdFlutter.getVersionForRevision(
      flutterRevision: flutterRevision,
    );
    // Protocol 3 uses delegated signing outside the legacy patch key API.
    final signing = releaser.signing;
    if (signing != null) {
      usageException('Protocol 3 cannot use a legacy patch signing key.');
    }
    if (upload) {
      return ReleaseManifest(
        file: file,
        appId: appId,
        flavor: flavor,
        target: target,
        releaseType: releaser.releaseType,
        releaseVersion: releaseVersion,
        flutterRevision: flutterRevision,
        flutterVersion: flutterVersion,
        shorebirdVersion: packageVersion,
        artifacts: artifacts,
        supplement: supplement,
        symbols: symbols,
        signing: signing,
        dartCode: const {},
        postReleaseInstructions: releaser.postReleaseInstructions,
      );
    }

    final ReleaseBuildProbe probe;
    try {
      probe = await releaseBuildCheck.probe(
        releaseType: releaser.releaseType,
        path: ReleaseBuildCheck.mainArtifact(artifacts).path,
        // Read from this same build, so it can't differ.
        version: false,
      );
    } on ReleaseBuildCheckException catch (error) {
      throw CommandError(
        message: error.problem,
        hint:
            "The release manifest records the build's compiled Dart code, "
            "so it can't be written without reading the build.",
        exitCode: ExitCode.software,
      );
    }
    return ReleaseManifest(
      file: file,
      appId: appId,
      flavor: flavor,
      target: target,
      releaseType: releaser.releaseType,
      releaseVersion: releaseVersion,
      flutterRevision: flutterRevision,
      flutterVersion: flutterVersion,
      shorebirdVersion: packageVersion,
      metadata: await releaseMetadata(releaser),
      artifacts: artifacts,
      supplement: supplement,
      supplementSha256: supplement == null
          ? null
          : await ReleaseManifest.sha256OfDirectory(Directory(supplement.path)),
      symbols: symbols,
      signing: signing,
      dartCode: probe.dartCode,
      postReleaseInstructions: releaser.postReleaseInstructions,
    );
  }

  /// The symbol index [index] of [arch], for a release manifest: where the
  /// build left it, if that is inside the project at [projectRoot] (a
  /// manifest lists only paths inside its project), otherwise copied into
  /// `build/shorebird/symbols/` (a `--split-debug-info` outside the project,
  /// such as `../symbols` or a CI temp directory). An index is small.
  Future<ReleaseManifestSymbols> _keepSymbolIndex(
    Arch arch,
    File index, {
    required Directory projectRoot,
  }) async {
    var kept = index.absolute;
    if (!p.isWithin(projectRoot.absolute.path, kept.path)) {
      final copy = File(
        p.join(
          projectRoot.absolute.path,
          defaultSplitDebugInfoPath,
          p.basename(kept.path),
        ),
      )..parent.createSync(recursive: true);
      kept = kept.copySync(copy.path);
    }
    return (
      arch: arch.arch,
      path: kept.path,
      sha256: await ReleaseManifest.sha256OfFile(kept),
    );
  }

  /// Checks the build of [manifest], a release `shorebird release` just
  /// built and is about to publish, as [ReleaseBuildCheck.checkBuilt] does,
  /// and records what it found for the build history record.
  ///
  /// Only warns: the checks are new, and a reader that is wrong about a good
  /// build must not stop its release. What each run found is recorded so
  /// the readers can be shown right before they can stop one.
  @visibleForTesting
  Future<void> checkBuiltRelease(ReleaseManifest manifest) async {
    try {
      await releaseBuildCheck.checkBuilt(
        releaseType: manifest.releaseType,
        path: ReleaseBuildCheck.mainArtifact(manifest.artifacts).path,
        appId: manifest.appId,
      );
      _buildCheck = {'result': 'passed'};
    } on ReleaseBuildCheckException catch (error) {
      _warnAboutBuild(kind: error.kind, problem: error.problem);
    } on Object catch (error) {
      // A reader that fails some other way must not stop the release either.
      _warnAboutBuild(
        kind: ReleaseBuildCheckKind.unreadable,
        problem: 'Could not read the build ($error).',
      );
    }
  }

  void _warnAboutBuild({
    required ReleaseBuildCheckKind kind,
    required String problem,
  }) {
    _buildCheck = {'result': 'warned', 'check': kind.jsonName};
    logger.warn(
      "Shorebird's check of this build found a problem: $problem\n"
      "This is only a warning: it doesn't stop the release.",
    );
  }

  /// [path], quoted for the user's shell if it needs to be: in double quotes
  /// on Windows (where paths can't contain them), in single quotes elsewhere.
  @visibleForTesting
  static String shellQuote(String path) {
    final safe = platform.isWindows
        ? RegExp(r'^[A-Za-z0-9_./\\:~+=@%-]+$')
        : RegExp(r'^[A-Za-z0-9_./:~+=@%-]+$');
    if (safe.hasMatch(path)) return path;
    if (platform.isWindows) return '"$path"';
    return "'${path.replaceAll("'", r"'\''")}'";
  }

  final Map<String, String> _builtFinalHosts = {};

  /// Stages a verified build and requests protocol 3 admission when its
  /// complete, signed distribution is available.
  Future<Release> _publishRelease(
    ReleaseManifest manifest, {
    required AppMetadata app,
    required Releaser releaser,
  }) async {
    final appId = manifest.appId;
    final platform = manifest.platform;

    final existingRelease = await codePushClientWrapper.maybeGetRelease(
      appId: appId,
      releaseVersion: manifest.releaseVersion,
    );
    printReleaseSummary(
      app: app,
      manifest: manifest,
    );

    final release =
        existingRelease ??
        await codePushClientWrapper.createRelease(
          appId: appId,
          version: manifest.releaseVersion,
          flutterRevision: manifest.flutterRevision,
          flutterVersion: manifest.flutterVersion,
          platform: platform,
          selectionProtocol: 3,
        );
    if (release.selectionProtocol != 3 ||
        release.flutterRevision != manifest.flutterRevision ||
        release.appId != appId ||
        release.version != manifest.releaseVersion) {
      usageException(
        'The server release does not match this protocol 3 build. '
        'Use a new release version.',
      );
    }
    final status = release.platforms[platform]?.status;
    if (status != null && status != ReleaseStatus.draft) {
      usageException(
        'A published platform cannot be rebuilt. Use a new release version.',
      );
    }
    _buildRun?.releaseId = release.id;

    await blameFailureOn(
      _buildRun,
      BuildRunFailureReason.uploadFailed,
      () async {
        await codePushClientWrapper.uploadReleaseArtifacts(
          appId: appId,
          releaseId: release.id,
          sources: manifest.artifacts,
          signing: manifest.signing,
        );
        // Both uploads run while the release is a draft on this platform,
        // and `shorebird patch` refuses a release that is not active on its
        // platform. A run stopped between them leaves a release nothing can
        // patch until it is released again.
        if (manifest.supplement case final supplement?) {
          releaser.stampSupplement(
            Directory(supplement.path),
            release.id,
            release.version,
          );
          await codePushClientWrapper.uploadReleaseArtifacts(
            appId: appId,
            releaseId: release.id,
            sources: [supplement],
            signing: manifest.signing,
            message: 'Uploading supplement artifacts',
          );
        }
        // The manifest holds symbols only if crash reporting was on when the
        // release was built; they are uploaded only while it is still on.
        if (app.crashReportingEnabled) {
          for (final symbols in manifest.symbols) {
            await codePushClientWrapper.createReleaseSymbols(
              appId: appId,
              releaseId: release.id,
              platform: platform,
              arch: symbols.arch,
              format: SymbolsFormat.sbsymbols,
              symbols: File(symbols.path),
            );
          }
        }
      },
    );

    artifactBuilder.writeBuildTraceSummary();
    var published = false;
    if (results['stage-only'] != true) {
      final hosts = {
        ..._builtFinalHosts,
        ...parseV3Hosts(results['final-host'] as List<String>? ?? const []),
      };
      final arches = releaser.nativeSelectionArches.isEmpty
          ? [releaser.interpreterArchitecture.arch]
          : releaser.nativeSelectionArches;
      if (arches.every(
        (arch) =>
            hosts.containsKey(platform.name) ||
            hosts.containsKey('${platform.name}/$arch'),
      )) {
        final workPath = results['authority-work-dir'] as String?;
        final envelopePath = results['authority-envelope'] as String?;
        published = await V3ReleasePublication(
          appId: appId,
          release: release,
          platform: platform,
          arches: arches,
          hosts: hosts,
          patchGroups: patchGroups,
          nativeLimit: shorebirdEnv.getShorebirdYaml()?.nativePatchMaxBytes,
          workDirectory: workPath == null ? null : Directory(workPath),
          envelopeFile: envelopePath == null ? null : File(envelopePath),
        ).registerAndActivate();
      } else {
        logger.info(
          'Run shorebird release-finalize with the complete architecture set '
          'and its finished --final-host distribution to activate this draft.',
        );
      }
    }

    if (!published && patchGroups.isNotEmpty) {
      logger.warn(
        'Patch groups have not been attached. Repeat --patch-group on '
        'shorebird release-finalize when you activate the draft.',
      );
    }

    logger
      ..success('''

✅ ${published ? 'Published' : 'Staged'} Release ${release.version}!''')
      ..info(releaser.postReleaseInstructions);

    if (published) printPatchInstructions(manifest);
    return _refreshReleaseForJson(release);
  }

  /// [version] and [revision] as `shorebird flutter versions` shows them.
  String _formatFlutter(String? version, String revision) =>
      shorebirdFlutter.formatVersion(revision: revision, version: version);

  /// Returns [release] as it is now, for the JSON envelope.
  ///
  /// The Release in hand predates its activation, so its status for this
  /// platform still reads draft. A caller reading the envelope should see the
  /// release as it is now, which costs one fetch and is only paid when there
  /// is an envelope to fill.
  ///
  /// Best-effort, because by this point the release is published: a refresh
  /// that fails must not turn a run that succeeded into a failed one.
  Future<Release> _refreshReleaseForJson(Release release) async {
    if (!isJsonMode) return release;
    try {
      final refreshed = await codePushClientWrapper.maybeGetRelease(
        appId: release.appId,
        releaseVersion: release.version,
      );
      return refreshed ?? release;
    } on Exception {
      return release;
    }
  }

  void _requireProtocol3() {
    final source = shorebirdEnv.getShorebirdYaml()?.selectionProtocol;
    if (source != null && source != 3) {
      usageException('New hardened releases require selection_protocol: 3.');
    }
  }

  void _assertProtocol3Runtime(Releaser releaser) {
    final type = releaser.releaseType;
    final yaml = shorebirdEnv.getShorebirdYaml();
    final native = NativeSelectionArchive.platforms.contains(
      type.releasePlatform.name,
    );
    final supported = switch (yaml?.aotPatchRuntimeMode) {
      null || open_patch.runtimeModeNativeAot => native,
      open_patch.runtimeModeDartBytecodeInterpreter => const {
        ReleaseType.ios,
        ReleaseType.iosFramework,
        ReleaseType.macos,
      }.contains(type),
      open_patch.runtimeModeIosAotLink => type == ReleaseType.ios,
      _ => false,
    };
    if (!supported) {
      usageException(
        'Protocol 3 requires a supported native, Apple interpreter or '
        'iOS AOT link host.',
      );
    }
    if (upload &&
        const {ReleaseType.aar, ReleaseType.iosFramework}.contains(type) &&
        results['stage-only'] != true) {
      usageException(
        'Use --stage-only for a library release. Admission requires the signed host app.',
      );
    }
  }

  /// Validates arguments that are common to all release types.
  Future<BytecodeProfile?> assertArgsAreValid(Releaser releaser) async {
    if (results['dry-run'] == true && !upload) {
      logger.err(
        '--dry-run and --no-upload cannot be used together: --no-upload '
        'already checks the build without publishing it.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }

    // Checked here, as `shorebird patch` does, so a typo fails the release
    // rather than silently building with the default.
    final ddMaxBytes = results[CommonArguments.ddMaxBytesArg.name] as String?;
    if (ddMaxBytes != null && (int.tryParse(ddMaxBytes) ?? -1) < 0) {
      usageException(
        '--${CommonArguments.ddMaxBytesArg.name} must be a non-negative '
        'integer (got $ddMaxBytes).',
      );
    }

    assertPublicKeyArgsValid();
    final bytecodeProfile = assertSecurityProfileAdmitted(releaser);

    _requireProtocol3();
    final version = await shorebirdFlutter.resolveFlutterVersion(
      shorebirdEnv.flutterRevision,
    );
    final minimumFlutterVersion = releaser.minimumFlutterVersion;
    if (version != null && !version.satisfiesFloor(minimumFlutterVersion)) {
      logger.err('''
At least Flutter $minimumFlutterVersion is required to release with `${releaser.releaseType.cliName}`.
For more information see: ${supportedFlutterVersionsUrl.toLink()}''');
      throw ProcessExit(ExitCode.usage.code);
    }

    if (releaser.useObfuscation &&
        patchesLinkAgainstRelease(releaser.releaseType.releasePlatform) &&
        version != null &&
        !version.satisfiesFloor(minimumObfuscationFlutterVersion)) {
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
  /// The production toolchain signs build manifests. The release record
  /// binds their digests to its profile and delegated authority.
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

    if (!results.patchSigningEnabled ||
        results.wasParsed(CommonArguments.publicKeyArg.name) ||
        results.wasParsed(CommonArguments.publicKeyCmd.name)) {
      usageException(
        'Protocol 3 uses independently delegated artifact signing. '
        'Remove the legacy patch signing flags.',
      );
    }

    // toolchain_id describes only the installed toolchain, so a hardened
    // release must be built with its pinned Flutter.
    final flutterVersion = results['flutter-version'] as String? ?? 'latest';
    if (_projectFlutterPin case final pin?) {
      _validateProjectFlutterPin(pin);
    } else if (flutterVersion != 'latest' &&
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
    'SHOREBIRD_APP_ID',
    'SHOREBIRD_RELEASE_VERSION',
    'SHOREBIRD_RELEASE_SUPPLEMENT_DIR',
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
    v3ProtocolVariable: '3',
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
    if (configuredBuildId != releaseVersion) {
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
        validateMacosFullReplacementBuildArgs(
          results.forwardedArgs,
          managed: toolchainSecurity.profile.isHardened,
        );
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

  /// Protocol 3 fixes the platform's architecture set at activation.
  Future<void> ensureVersionIsReleasable({
    required String version,
    required String flutterRevision,
    required Releaser releaser,
  }) async {
    final releasePlatform = releaser.releaseType.releasePlatform;
    final existingRelease = await codePushClientWrapper.maybeGetRelease(
      appId: appId,
      releaseVersion: version,
    );

    if (existingRelease != null) {
      if (existingRelease.selectionProtocol != 3) {
        usageException(
          'The release version belongs to an older selection protocol. '
          'Use a new version.',
        );
      }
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

        _buildRun?.failWith(BuildRunFailureReason.releaseIncompatible);
        throw CommandError(
          message:
              'Release $version was built with Flutter '
              '$formattedExistingReleaseVersion, not '
              '$formattedCurrentReleaseVersion. All platforms of a release '
              'must use the same Flutter.',
          hint:
              'Use the production toolchain pinned to '
              '${existingRelease.flutterRevision}, or bump '
              'the release version to use another Flutter.',
          exitCode: ExitCode.software,
        );
      }
    }
  }

  /// Prints a summary of the release [manifest] describes, about to be
  /// published.
  void printReleaseSummary({
    required AppMetadata app,
    required ReleaseManifest manifest,
  }) {
    final flutter = _formatFlutter(
      manifest.flutterVersion,
      manifest.flutterRevision,
    );
    // TODO(bryanoltman): include archs in the summary for android
    // (and other platforms?)
    final summary = [
      '''📱 App: ${lightCyan.wrap(app.displayName)} ${lightCyan.wrap('(${app.appId})')}''',
      if (manifest.flavor case final flavor?)
        '🍧 Flavor: ${lightCyan.wrap(flavor)}',
      '📦 Release Version: ${lightCyan.wrap(manifest.releaseVersion)}',
      '🕹️  Platform: ${lightCyan.wrap(manifest.platform.name)}',
      '🐦 Flutter Version: ${lightCyan.wrap(flutter)}',
      switch (manifest.signing?.mode) {
        null => '🔏 Patch Signing: ${lightCyan.wrap('delegated authority')}',
        ReleaseSigningMode.managed =>
          '🔏 Patch Signing: ${lightCyan.wrap('Shorebird-managed key')}',
        ReleaseSigningMode.customer =>
          '🔏 Patch Signing: ${lightCyan.wrap('your key')}',
        ReleaseSigningMode.unsigned =>
          '🔏 Patch Signing: ${yellow.wrap('off')}',
      },
    ];

    logger.info('''

${styleBold.wrap(lightGreen.wrap('🚀 Ready to create a new release!'))}

${summary.join('\n')}
''');
  }

  /// The metadata recorded on the release when it is marked active, written
  /// into its manifest once it is built.
  ///
  /// Writes the build-trace summary first, so its aggregate timings reflect
  /// the build.
  Future<Json> releaseMetadata(Releaser releaser) async {
    // No-op when tracing wasn't set up (older Flutter pin).
    artifactBuilder.writeBuildTraceSummary();

    final metadata = (await _releaseMetadata(releaser)).toJson();
    _buildRun?.metadata = metadata;
    return metadata;
  }

  /// The metadata sent with the release, describing how [releaser] built
  /// it. Must run with [shorebirdEnv] scoped to the release's Flutter.
  Future<UpdateReleaseMetadata> _releaseMetadata(Releaser releaser) {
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
      securityRecord: _releaseRecord,
    );
    return releaser.updatedReleaseMetadata(baseMetadata);
  }

  /// Instructions explaining how to patch the release [manifest] describes,
  /// once it is published.
  void printPatchInstructions(ReleaseManifest manifest) {
    final baseCommand = [
      'shorebird patch',
      '--platforms=${manifest.releaseType.cliName}',
      if (manifest.flavor case final flavor?) '--flavor=$flavor',
      if (manifest.target case final target?) '--target=$target',
    ].join(' ');
    logger.info(
      '''To create a patch for this release, run ${lightCyan.wrap('$baseCommand --release-version=${manifest.releaseVersion}')}''',
    );
  }
}
