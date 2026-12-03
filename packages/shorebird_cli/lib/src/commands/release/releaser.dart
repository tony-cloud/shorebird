import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart' as open_patch;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:shorebird_cli/src/archive_analysis/native_selection_archive.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_bytecode_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_replacement_host.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/code_signer.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/metadata/metadata.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/split_debug_info.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';

export 'package:pub_semver/pub_semver.dart';

/// {@template releaser}
/// Executes platform-specific functionality to create a release.
/// {@endtemplate}
abstract class Releaser {
  /// {@macro releaser}
  Releaser({
    required this.argResults,
    required this.flavor,
    required this.target,
  });

  /// The arguments passed to the command.
  final ArgResults argResults;

  /// The flavor of the release, if any. This is the --flavor argument passed to
  /// the release command.
  final String? flavor;

  /// The target script to run, if any. This is the --target argument passed to
  /// the release command.
  final String? target;

  /// The minimum Flutter version required to create a release of this type.
  Version get minimumFlutterVersion =>
      minimumReleaseFlutterVersion(releaseType);

  /// The type of artifact we are creating a release for.
  ReleaseType get releaseType;

  /// The root directory of the current project.
  Directory get projectRoot => shorebirdEnv.getShorebirdProjectRoot()!;

  /// The human-readable description of the release artifact being built (e.g.,
  /// "Android app", "iOS app").
  String get artifactDisplayName;

  /// Asserts that the command can be run.
  Future<void> assertPreconditions();

  /// Asserts that the combination arguments passed to the command are valid.
  Future<void> assertArgsAreValid();

  /// Rejects `--release-version`, which is only valid for releases whose
  /// version cannot be inferred from the built artifact (aar, ios-framework).
  /// Call from [assertArgsAreValid] in releasers that read the version from
  /// the built app.
  void assertReleaseVersionFlagNotProvided() {
    if (argResults.wasParsed('release-version')) {
      logger.err(
        '''
The "--release-version" flag is only supported for aar and ios-framework releases.

To change the version of this release, change your app's version in your pubspec.yaml.''',
      );
      throw ProcessExit(ExitCode.usage.code);
    }
  }

  /// Builds the release artifacts for the given platform. Returns the "primary"
  /// artifact for the platform (e.g. the AAB for Android, the IPA for iOS).
  ///
  /// Implementations run their Flutter build through [runReleaseBuild].
  Future<FileSystemEntity> buildReleaseArtifacts();

  /// Explicit interpreter architecture; existing iOS callers remain ARM64.
  Arch get interpreterArchitecture =>
      releaseType == ReleaseType.macos &&
          validateMacosFullReplacementBuildArgs(argResults.forwardedArgs) ==
              'x64'
      ? Arch.x86_64
      : Arch.arm64;

  /// Selection protocol admitted by the stock release command.
  int? publicationSelectionProtocol;

  /// Required selection protocol for this release build.
  int get selectionProtocol =>
      publicationSelectionProtocol ??
      shorebirdEnv.getShorebirdYaml()?.selectionProtocol ??
      1;

  /// Native package and architecture set produced by this releaser.
  FileSystemEntity? get nativeSelectionPackage => null;

  /// Complete wire architecture set produced by this native build.
  List<String> get nativeSelectionArches => const [];

  /// Runs a release's Flutter [build] with the arguments every release build
  /// shares, then checks the build produced what those arguments promised.
  ///
  /// Before building, [clearSupplementDirectory] removes the previous build's
  /// supplement output. [build] receives the user's forwarded arguments plus
  /// the `--split-debug-info` default and obfuscation map options (see
  /// [addSplitDebugInfoDefault] and [addObfuscationMapArgs]), and the encoded
  /// public key (see [resolvePatchSigningKey]). Once it returns,
  /// [verifyObfuscationMap] checks that an obfuscated build saved its
  /// obfuscation map.
  Future<T> runReleaseBuild<T>(
    Future<T> Function(List<String> buildArgs, String? base64PublicKey) build,
  ) async {
    clearSupplementDirectory();
    final base64PublicKey = await resolvePatchSigningKey();
    if (requireManagedSigning &&
        (base64PublicKey == null ||
            signing?.mode != ReleaseSigningMode.managed)) {
      final resolved = base64PublicKey == null
          ? 'no key'
          : 'a ${signing?.mode.value} key';
      throw ArtifactBuildException(
        'A hardened release must embed the Shorebird-managed patch signing '
        'key, but this build resolved $resolved.',
      );
    }
    final buildArgs = [...argResults.forwardedArgs];
    addSplitDebugInfoDefault(buildArgs);
    await addObfuscationMapArgs(buildArgs);
    final yaml = shorebirdEnv.getShorebirdYaml();
    if (releaseType == ReleaseType.macos &&
        (yaml?.aotPatchFullReplacement ?? false) &&
        yaml?.aotPatchRuntimeMode != 'dart-bytecode-interpreter') {
      throw ArtifactBuildException(
        'macOS full replacement requires the Dart bytecode interpreter '
        'runtime policy.',
      );
    }
    if ((yaml?.aotPatchFullReplacement ?? false) &&
        !const {
          ReleaseType.ios,
          ReleaseType.iosFramework,
          ReleaseType.macos,
        }.contains(releaseType)) {
      throw ArtifactBuildException(
        'Full replacement currently requires an iOS release.',
      );
    }
    if ((yaml?.aotPatchFullReplacement ?? false) && useObfuscation) {
      throw ArtifactBuildException(
        'Full replacement requires an interpreter '
        'release without --obfuscate.',
      );
    }
    final interpreter =
        const {
          ReleaseType.ios,
          ReleaseType.iosFramework,
          ReleaseType.macos,
        }.contains(releaseType) &&
        yaml?.aotPatchRuntimeMode == 'dart-bytecode-interpreter';
    if (selectionProtocol >= 2 &&
        NativeSelectionArchive.platforms.contains(
          releaseType.releasePlatform.name,
        )) {
      final version = yaml?.aotPatchAppBuildId;
      if (version == null ||
          version.isEmpty ||
          (selectionProtocol == 2 && base64PublicKey == null)) {
        throw ArtifactBuildException(
          'The native selection build requires an exact aot_patch_app_build_id.',
        );
      }
      final manifest = NativeSelectionManifest(
        appId: yaml!.getAppId(flavor: flavor),
        version: version,
        platform: releaseType.releasePlatform.name,
        arches: nativeSelectionArches,
      );
      final previous = artifactBuilder.iosInterpreterBuildEnvironment;
      artifactBuilder.iosInterpreterBuildEnvironment = {
        ...previous,
        'SHOREBIRD_NATIVE_SELECTION_MANIFEST': manifest.file.absolute.path,
      };
      try {
        manifest.write();
        await build(buildArgs, base64PublicKey);
        final libraries = NativeSelectionArchive.baselines(
          nativeSelectionPackage!,
          manifest.platform,
          manifest.arches,
          component: releaseType == ReleaseType.aar,
        );
        final scopes = {
          for (final entry in libraries.entries)
            entry.key: ReleaseSelectionScope(
              appId: manifest.appId,
              releaseVersion: version,
              platform: manifest.platform,
              arch: entry.key,
              baseArtifactHash: sha256.convert(entry.value).toString(),
              hostAbiHash: null,
              runtimeProfile: 'native-aot',
            ),
        };
        manifest.write(scopes: scopes, baselines: libraries);
        final result = await build(buildArgs, base64PublicKey);
        final sealedLibraries = NativeSelectionArchive.baselines(
          nativeSelectionPackage!,
          manifest.platform,
          manifest.arches,
          component: releaseType == ReleaseType.aar,
        );
        for (final arch in manifest.arches) {
          if (sha256.convert(sealedLibraries[arch]!).toString() !=
              scopes[arch]!.baseArtifactHash) {
            throw ArtifactBuildException(
              'Sealed build changed packaged native AOT bytes; '
              'refusing publication.',
            );
          }
        }
        NativeSelectionArchive.verify(
          nativeSelectionPackage!,
          appId: manifest.appId,
          version: version,
          platform: manifest.platform,
          arches: manifest.arches,
          expectedPublicKey: base64PublicKey,
          expectedNativePatchMaxBytes: yaml.nativePatchMaxBytes,
          protocol: selectionProtocol,
          component: releaseType == ReleaseType.aar,
          expectedScopes: scopes,
        );
        verifyObfuscationMap();
        return result;
      } finally {
        artifactBuilder.iosInterpreterBuildEnvironment = previous;
        manifest.dispose();
      }
    }
    File? baseline;
    IosReplacementHost? replacementHost;
    List<String>? bytecodeDartDefines;
    Map<String, String>? previousEnvironment;
    if (interpreter) {
      final targetOS = releaseType == ReleaseType.macos ? 'macos' : 'ios';
      if (targetOS == 'macos') {
        if (!(yaml?.aotPatchFullReplacement ?? false) ||
            (yaml?.aotPatchStructuralUpdates ?? false)) {
          throw ArtifactBuildException(
            'macOS interpreter releases require the complete full-replacement '
            'profile; body-only and additive profiles are unsupported.',
          );
        }
        validateMacosFullReplacementBuildArgs(
          buildArgs,
          managed: toolchainSecurity.profile.isHardened,
        );
      }
      await shorebirdFlutter.refreshVersionMetadata();
      final bytecodeBuilder = IosBytecodeBuilder(
        projectRoot: projectRoot,
        target: target,
        flavor: flavor,
        targetOS: targetOS,
        targetArch: interpreterArchitecture == Arch.x86_64 ? 'x64' : 'arm64',
      );
      final fullReplacement = yaml!.aotPatchFullReplacement ?? false;
      if (fullReplacement) {
        replacementHost = targetOS == 'macos'
            ? await iosReplacementHostResolver.resolve(
                targetOS: targetOS,
                targetArch: interpreterArchitecture == Arch.x86_64
                    ? 'x64'
                    : 'arm64',
              )
            : await iosReplacementHostResolver.resolve();
      }
      bytecodeDartDefines = List.unmodifiable(
        bytecodeBuilder.dartDefinesForBytecode(buildArgs),
      );
      baseline = await bytecodeBuilder.build(
        outputPath: p.join(
          projectRoot.path,
          'build',
          '${targetOS}_interpreter_baseline.bytecode',
        ),
        buildArgs: buildArgs,
        dartDefines: bytecodeDartDefines,
        structuralUpdates: yaml.aotPatchStructuralUpdates ?? false,
        fullReplacement: fullReplacement,
        hostAbi: replacementHost?.hostAbi,
      );
      if (targetOS == 'macos') {
        final bundled = open_patch.FullReplacementBundle.decode(
          baseline.readAsBytesSync(),
          bytecodeProfileDigest: admittedBytecodeProfile?.digest,
        );
        if (!bundled.manifest.isBaseline ||
            bundled.manifest.hostAbiHex != replacementHost!.hostAbi) {
          throw ArtifactBuildException(
            'macOS release compiler did not produce a baseline bound to '
            'the selected native host.',
          );
        }
      }
      final measured = sha256.convert(baseline.readAsBytesSync()).toString();
      final configured = yaml.aotPatchBaseSnapshotHash;
      if (configured != null && configured != measured) {
        throw ArtifactBuildException(
          'Configured base snapshot hash differs from compiled baseline '
          'bytecode. Remove aot_patch_base_snapshot_hash to derive it '
          'automatically.',
        );
      }
      ReleaseSelectionScope? selectionScope;
      if (selectionProtocol >= 2) {
        final version = yaml.aotPatchAppBuildId;
        if (version == null || version.isEmpty) {
          throw ArtifactBuildException(
            'The selection protocol requires aot_patch_app_build_id equal to the exact '
            'release version (including build number).',
          );
        }
        selectionScope = ReleaseSelectionScope(
          appId: yaml.getAppId(flavor: flavor),
          releaseVersion: version,
          platform: targetOS,
          arch: interpreterArchitecture.arch,
          baseArtifactHash: measured,
          hostAbiHash: replacementHost?.hostAbi,
          runtimeProfile: fullReplacement
              ? 'interpreter-full'
              : (yaml.aotPatchStructuralUpdates ?? false)
              ? 'interpreter-structural'
              : 'interpreter-body',
        );
      }
      previousEnvironment = artifactBuilder.iosInterpreterBuildEnvironment;
      artifactBuilder.iosInterpreterBuildEnvironment = {
        ...previousEnvironment,
        'SHOREBIRD_AOT_BASE_SNAPSHOT_HASH': measured,
        if (selectionScope != null) ...{
          'SHOREBIRD_RELEASE_SCOPE': jsonEncode(selectionScope.toJson()),
          'SHOREBIRD_INTERPRETER_BASE': baseline.absolute.path,
        },
        'SHOREBIRD_AOT_PATCH_SDK_HASH':
            yaml.aotPatchSdkHash ?? shorebirdEnv.shorebirdEngineRevision,
        if (fullReplacement) ...{
          'SHOREBIRD_AOT_REPLACEMENT_BASE': baseline.absolute.path,
          'SHOREBIRD_AOT_HOST_ABI': replacementHost!.hostAbi,
        },
      };
    }
    try {
      final result = await build(buildArgs, base64PublicKey);
      verifyObfuscationMap();
      if (baseline != null) {
        final supplement = Directory(
          p.join(
            projectRoot.path,
            'build',
            supplementPlatformSubdir,
            'shorebird',
          ),
        )..createSync(recursive: true);
        baseline.copySync(
          p.join(supplement.path, IosBytecodeBuilder.baselineFileName),
        );
        File(
          p.join(supplement.path, IosBytecodeBuilder.manifestFileName),
        ).writeAsStringSync(
          jsonEncode({
            'version': 1,
            if (selectionProtocol >= 2) 'selection_protocol': selectionProtocol,
            'structural_updates': yaml!.aotPatchStructuralUpdates ?? false,
            if (replacementHost != null) ...{
              'full_replacement': true,
              ...replacementHost.manifest,
            },
            'app_id': yaml.getAppId(flavor: flavor),
            'compiled_app_build_id': yaml.aotPatchAppBuildId,
            'base_flavor_id': yaml.aotPatchBaseFlavorId,
            'base_license_type': yaml.aotPatchBaseLicenseType,
            'flavor_id': yaml.aotPatchFlavorId,
            'license_type': yaml.aotPatchLicenseType,
            'obfuscation_map_hash': yaml.aotPatchObfuscationMapHash,
            'sdk_hash':
                yaml.aotPatchSdkHash ?? shorebirdEnv.shorebirdEngineRevision,
            'key_id': yaml.aotPatchKeyId,
            'base_snapshot_hash': sha256
                .convert(baseline.readAsBytesSync())
                .toString(),
            'entrypoint': p.relative(
              target != null && p.isAbsolute(target!)
                  ? target!
                  : p.join(projectRoot.path, target ?? 'lib/main.dart'),
              from: projectRoot.path,
            ),
            'dart_defines': bytecodeDartDefines,
            'defines_sha256': sha256
                .convert(utf8.encode(jsonEncode(bytecodeDartDefines)))
                .toString(),
          }),
        );
      }
      return result;
    } finally {
      if (previousEnvironment != null) {
        artifactBuilder.iosInterpreterBuildEnvironment = previousEnvironment;
      }
    }
  }

  /// Uploads the release artifacts to the CodePush server.
  ///
  /// The supplement artifact is uploaded separately, by
  /// [uploadSupplementArtifact].
  Future<void> uploadReleaseArtifacts({
    required Release release,
    required String appId,
  });

  /// Creates a copy of [metadata] with releaser-specific fields updated.
  Future<UpdateReleaseMetadata> updatedReleaseMetadata(
    UpdateReleaseMetadata metadata,
  ) async {
    return metadata;
  }

  /// Instructions explaining next steps after running `shorebird release`. This
  /// could include how to upload the generated artifact to a store and how to
  /// patch the release.
  String get postReleaseInstructions;

  /// Extracts the release version from the compiled artifact.
  ///
  /// We extract the release version from the compiled artifact because we can
  /// be 100% certain that the artifact will report that same number when making
  /// patch check requests.
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  });

  /// Gets the base64-encoded public key from either file or command.
  ///
  /// Returns null if no public key is configured.
  Future<String?> getEncodedPublicKey() => argResults.getEncodedPublicKey();

  /// Whether this release must embed the Shorebird-managed key. When set,
  /// [runReleaseBuild] refuses to build unless [resolvePatchSigningKey]
  /// returned a managed key.
  bool requireManagedSigning = false;

  /// How this platform's build is signed for patch signing. Set by
  /// [resolvePatchSigningKey]; null until the build runs.
  ArtifactSigningRequest? signing;

  /// Decides which public key this platform's build embeds, sets [signing]
  /// to match, and returns the key base64-encoded, or null if the build
  /// embeds none.
  ///
  /// A key passed with --public-key-path or --public-key-cmd is the
  /// customer's, who signs every patch. Otherwise the build embeds the
  /// managed key the server returns for the app, and Shorebird signs every
  /// patch; a failed fetch fails the release, so it never silently goes
  /// unsigned. With --no-patch-signing the build embeds no key.
  Future<String?> resolvePatchSigningKey() async {
    if (selectionProtocol == 3) return null;
    final customerKey = await getEncodedPublicKey();
    if (customerKey != null) {
      signing = const ArtifactSigningRequest(
        mode: ReleaseSigningMode.customer,
      );
      return customerKey;
    }
    if (!argResults.patchSigningEnabled) {
      signing = const ArtifactSigningRequest(
        mode: ReleaseSigningMode.unsigned,
      );
      return null;
    }
    final SigningKey signingKey;
    try {
      signingKey = await codePushClientWrapper.getSigningKey(
        appId: shorebirdEnv.getShorebirdYaml()!.getAppId(flavor: flavor),
      );
    } on ProcessExit {
      // The fetch already said why it failed; say what the user can do.
      logger.info(
        'Confirm managed signing is enabled for this app and that your '
        'account can access its signing key, then retry the release.',
      );
      rethrow;
    }
    signing = ArtifactSigningRequest(
      mode: ReleaseSigningMode.managed,
      keyId: signingKey.id,
    );
    return codeSigner.base64PublicKeyFromPem(signingKey.publicKeyPem);
  }

  /// Whether the user is building with obfuscation. Checks for `--obfuscate`
  /// both as a parsed flag and after the `--` separator, since it can be
  /// passed either to Shorebird directly or forwarded to Flutter.
  bool get useObfuscation => argResults.flagPresent('obfuscate');

  /// DD table cascade byte threshold for the release build.
  ///
  /// Passed to Flutter tools via the SHOREBIRD_DD_MAX_BYTES environment
  /// variable for backwards compatibility: older Flutter builds that don't
  /// recognize the variable will silently ignore it, whereas an unknown
  /// command-line flag would cause a build failure.
  ///
  /// The CLI option (`--dd-max-bytes`) carries `defaultsTo: '10000'`, so the
  /// default-enabled case arrives here as the string `'10000'`. We rely on
  /// the option-parsing default rather than re-defaulting null here, so
  /// callers that explicitly stub `argResults['dd-max-bytes']` to null
  /// (e.g. tests, programmatic invocations) get DD-disabled rather than
  /// silently re-enabled.
  ///
  /// Returns null when DD should be disabled: the option is absent, or the
  /// value is `0` (the user's "disable DD" knob), or the value is malformed.
  int? get ddMaxBytes {
    final value = argResults[CommonArguments.ddMaxBytesArg.name] as String?;
    if (value == null) return null;
    final parsed = int.tryParse(value);
    return (parsed != null && parsed > 0) ? parsed : null;
  }

  /// Path where the obfuscation map is saved during obfuscated builds.
  String get obfuscationMapPath => p.join(
    projectRoot.path,
    'build',
    'shorebird',
    'obfuscation_map.json',
  );

  /// Auto-adds --split-debug-info when --obfuscate is used without it.
  void addSplitDebugInfoDefault(List<String> buildArgs) {
    final splitDebugInfo = splitDebugInfoDefault(
      obfuscate: useObfuscation,
      hasSplitDebugInfo: buildArgs.any(
        (a) => a.startsWith('--split-debug-info'),
      ),
    );
    if (splitDebugInfo != null) buildArgs.add(splitDebugInfo);
  }

  /// Adds obfuscation-related gen_snapshot options to [buildArgs].
  ///
  /// When obfuscation is enabled, passes --save-obfuscation-map to capture
  /// the mapping. Conditionally passes --strip to remove unobfuscated DWARF
  /// debugging information from the compiled snapshot, since the DWARF
  /// sections would otherwise leak identifiers that obfuscation was meant
  /// to hide.
  ///
  /// On Android, --strip is only passed for Flutter versions older than
  /// 3.44. From 3.44 onward, upstream Flutter PR
  /// https://github.com/flutter/flutter/pull/181275 (merged 2026-01-26)
  /// made AGP responsible for stripping `libapp.so` and emitting the
  /// matching `.sym` companion into the AAB's BUNDLE-METADATA. Passing
  /// --strip to gen_snapshot on 3.44+ pre-strips the snapshot, leaving AGP
  /// with nothing to strip. flutter_tools then fails the build with
  /// "libapp.so.sym or libapp.so.dbg not present when checking final
  /// appbundle for debug symbols." Letting AGP do the stripping preserves
  /// the obfuscation protection in the user-shipped APK (AGP uses
  /// `llvm-strip --strip-unneeded`, which removes the same DWARF sections
  /// that gen_snapshot --strip would have), while restoring the `.sym`
  /// companion that 3.44 requires. The `.sym` file containing the
  /// pre-strip DWARF is only retained in BUNDLE-METADATA, which Play
  /// strips before delivery to end-user devices, so the only readers are
  /// the developer's own Play Console crash dashboard.
  ///
  /// On non-Android platforms (iOS, macOS, Linux, Windows, iOS framework,
  /// AAR), AGP is not in the pipeline, so --strip is always passed
  /// regardless of Flutter version.
  Future<void> addObfuscationMapArgs(List<String> buildArgs) async {
    if (!useObfuscation) return;
    final mapDir = Directory(p.dirname(obfuscationMapPath));
    if (!mapDir.existsSync()) mapDir.createSync(recursive: true);
    buildArgs.add(
      '--extra-gen-snapshot-options=--save-obfuscation-map=$obfuscationMapPath',
    );

    final shouldPreStripInGenSnapshot = await shorebirdFlutter
        .shouldPreStripLibappInGenSnapshot(
          platform: releaseType.releasePlatform,
          flutterRevision: shorebirdEnv.flutterRevision,
        );

    if (shouldPreStripInGenSnapshot) {
      buildArgs.add('--extra-gen-snapshot-options=--strip');
    }
  }

  /// Platform subdirectory for the supplement directory (e.g. 'android',
  /// 'ios'). Used to construct `build/<platformSubdir>/shorebird/`.
  String get supplementPlatformSubdir;

  /// Arch string for the supplement artifact on the server (e.g.
  /// 'android_supplement').
  String get supplementArtifactArch;

  /// Deletes `build/<supplementPlatformSubdir>/shorebird/` if it exists, so
  /// that files a previous build left there (e.g. link supplements written by
  /// an older Flutter that did not clear the directory itself) cannot be
  /// uploaded as part of this release.
  void clearSupplementDirectory() {
    final supplementDir = Directory(
      p.join(projectRoot.path, 'build', supplementPlatformSubdir, 'shorebird'),
    );
    if (!supplementDir.existsSync()) return;
    logger.detail('Deleting stale supplement directory ${supplementDir.path}');
    supplementDir.deleteSync(recursive: true);
  }

  /// Assembles the supplement directory: copies the obfuscation map (if
  /// present) into the platform supplement dir. Returns the directory, or null
  /// if empty.
  Directory? assembleSupplementDirectory() {
    final obfuscationMapFile = File(obfuscationMapPath);
    final hasObfuscationMap = useObfuscation && obfuscationMapFile.existsSync();
    final supplementDir = artifactManager.getReleaseSupplementDirectory(
      platformSubdir: supplementPlatformSubdir,
      create: hasObfuscationMap,
    );
    if (supplementDir == null) return null;

    final targetMapFile = File(
      p.join(supplementDir.path, 'obfuscation_map.json'),
    );
    if (hasObfuscationMap) {
      obfuscationMapFile.copySync(targetMapFile.path);
    } else if (targetMapFile.existsSync()) {
      // Remove stale obfuscation map from a previous obfuscated build so that
      // the supplement doesn't incorrectly signal that this release was
      // obfuscated.
      logger.detail(
        'Removing stale obfuscation map from supplement directory. '
        'If this release should be obfuscated, re-run with --obfuscate.',
      );
      targetMapFile.deleteSync();
    }

    // Return null if the supplement directory is now empty (nothing to upload).
    // Note: currently the obfuscation map is the only supplement artifact. If
    // other supplement files are added in the future, this check (and the
    // stale-file cleanup above) should be updated to handle them explicitly.
    if (supplementDir.listSync().isEmpty) return null;

    return supplementDir;
  }

  /// Uploads the supplement artifact (e.g. obfuscation map) if one was
  /// assembled. `shorebird release` calls this right after
  /// [uploadReleaseArtifacts].
  ///
  // TODO(bdero): This is a separate network call from the primary artifact
  // upload, so an interruption between the two leaves the release without its
  // supplement. Now that the supplement drives patching decisions (e.g.
  // obfuscation), we should make this atomic or recoverable.
  // https://github.com/tony-cloud/shorebird/issues/3630
  Future<void> uploadSupplementArtifact({
    required String appId,
    required int releaseId,
    String? releaseVersion,
  }) async {
    final supplementDir = assembleSupplementDirectory();
    if (supplementDir != null) {
      final manifest = File(
        p.join(supplementDir.path, IosBytecodeBuilder.manifestFileName),
      );
      if (manifest.existsSync()) {
        final metadata = (jsonDecode(manifest.readAsStringSync()) as Map)
            .cast<String, dynamic>();
        metadata['release_id'] = releaseId;
        metadata['app_build_id'] = releaseVersion;
        manifest.writeAsStringSync(jsonEncode(metadata));
      }
      await codePushClientWrapper.createSupplementReleaseArtifact(
        appId: appId,
        releaseId: releaseId,
        platform: releaseType.releasePlatform,
        supplementDirectoryPath: supplementDir.path,
        arch: supplementArtifactArch,
        signing: signing,
      );
    }
  }

  /// Verifies the obfuscation map was generated after build.
  void verifyObfuscationMap() {
    if (!useObfuscation) return;
    final mapFile = File(obfuscationMapPath);
    if (!mapFile.existsSync()) {
      logger.err(
        'Obfuscation was enabled but the obfuscation map was not '
        'generated at $obfuscationMapPath',
      );
      throw ProcessExit(ExitCode.software.code);
    }
    logger.detail('Obfuscation map saved to $obfuscationMapPath');
  }
}
