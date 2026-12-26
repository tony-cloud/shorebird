import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart' as open_patch;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/command_error.dart';
import 'package:shorebird_cli/src/commands/apple_build_helpers.dart';
import 'package:shorebird_cli/src/commands/patch/apple_patcher_mixin.dart';
import 'package:shorebird_cli/src/commands/patch/ios_interpreter_patcher_mixin.dart';
import 'package:shorebird_cli/src/commands/patch/patch.dart';
import 'package:shorebird_cli/src/doctor.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/extensions/directory.dart';
import 'package:shorebird_cli/src/logging/shorebird_logger.dart';
import 'package:shorebird_cli/src/platform/apple/macho.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/validators/validators.dart';

/// {@template macos_patcher}
/// Functions to create and apply patches to a macOS release.
///
/// macOS is a desktop platform but deliberately not a [DesktopPatcher]: its
/// patches are built the Apple way and share their code with iOS through
/// [ApplePatcherMixin] instead. Unlike Linux and Windows, a macOS patch:
///
/// - covers each architecture the release has a slice for (arm64 and
///   x86_64 for a universal app), each with its own AOT snapshot built by
///   `gen_snapshot`, rather than one x86_64 library taken from the
///   `flutter build` output;
/// - uses the complete release App.framework/App as the diff base, matching
///   this open engine's whole-file updater contract;
/// - on releases whose arm64 engine runs patches through the interpreter
///   (see [releaseLinksArm64]), links its arm64 snapshot against the release
///   first, as iOS does, so code the patch didn't change runs from the
///   release's own machine code;
/// - archives the app with `ditto` rather than `zip`, and checks the
///   Podfile.lock hash and codesigning.
/// {@endtemplate}
class MacosPatcher extends Patcher
    with
        ApplePatcherMixin,
        ApplePodfileLockPatcherMixin,
        AppleLinkerPatcherMixin,
        IosInterpreterPatcherMixin {
  /// {@macro macos_patcher}
  MacosPatcher({
    required super.argParser,
    required super.argResults,
    required super.flavor,
    required super.target,
  });

  // The elf snapshot built for Apple Silicon macs.
  String get _arm64AotOutputPath =>
      p.join(shorebirdEnv.buildDirectory.path, 'out.arm64.aot');

  // The elf snapshot built for Intel macs.
  String get _x64AotOutputPath =>
      p.join(shorebirdEnv.buildDirectory.path, 'out.x64.aot');

  // The arm64 snapshot linked against the release, on releases that link it.
  String get _arm64VmcodeOutputPath =>
      p.join(shorebirdEnv.buildDirectory.path, 'out.arm64.vmcode');

  /// A link supplement file that only a release whose arm64 engine runs
  /// patches through the interpreter has in its `macos_supplement`.
  ///
  /// Flutter writes the link files for the macOS arm64 snapshot from the
  /// version whose engine runs arm64 patches through the interpreter
  /// (shorebirdtech/flutter#395 and #399, which land together). Earlier
  /// versions wrote only `App.ct/ft/dt.link`, from whichever architecture's
  /// build finished last, and never this file.
  static const arm64LinkMarkerFileName = 'App.ref.link';

  /// Whether the release whose supplement is [supplementDirectory] runs its
  /// arm64 patches through the interpreter, so the arm64 patch must be linked
  /// against it. Its engine and this patch's are the same: a patch builds
  /// with its release's Flutter.
  static bool releaseLinksArm64(Directory? supplementDirectory) =>
      supplementDirectory != null &&
      File(
        p.join(supplementDirectory.path, arm64LinkMarkerFileName),
      ).existsSync();

  @override
  ReleaseType get releaseType => ReleaseType.macos;

  @override
  String get iosPatchRuntimeMode =>
      shorebirdEnv.getShorebirdYaml()?.aotPatchRuntimeMode ??
      open_patch.runtimeModeNativeAot;

  @override
  String? get interpreterPodfileLockHash => shorebirdEnv.macosPodfileLockHash;

  @override
  bool get requiresReleaseVersionArg =>
      iosPatchRuntimeMode == open_patch.runtimeModeDartBytecodeInterpreter;

  @override
  Version? get minimumFlutterVersion => minimumSupportedMacosFlutterVersion;

  @override
  String get primaryReleaseArtifactArch => 'app';

  @override
  String? get supplementaryReleaseArtifactArch => 'macos_supplement';

  @override
  List<Validator> get applePlatformValidators =>
      // The executable memory entitlement depends on the release's Flutter,
      // which isn't installed yet: buildPatchArtifact checks it.
      MacosEntitlementsValidator.withoutExecutableMemoryCheck(
        doctor.macosCommandValidators,
      );

  @override
  String? get localPodfileLockHash => shorebirdEnv.macosPodfileLockHash;

  @override
  String get podfileLockRelativePath => 'macos/Podfile.lock';

  /// The names `flutter build macos` gives each architecture's split debug
  /// info. The patch's own `flutter build macos` step already writes these
  /// names, so the patch's gen_snapshot runs replace them with the symbols
  /// for the snapshots the patch ships.
  static const arm64SplitDebugInfoFileName = 'app.darwin-arm64.symbols';

  /// See [arm64SplitDebugInfoFileName].
  static const x64SplitDebugInfoFileName = 'app.darwin-x86_64.symbols';

  @override
  Map<Arch, String> get debugInfoFileNames => const {
    Arch.arm64: arm64SplitDebugInfoFileName,
    Arch.x86_64: x64SplitDebugInfoFileName,
  };

  @override
  Future<File> buildPatchArtifact({String? releaseVersion}) async {
    if ((shorebirdEnv.getShorebirdYaml()?.aotPatchFullReplacement ?? false) &&
        iosPatchRuntimeMode != open_patch.runtimeModeDartBytecodeInterpreter) {
      throw ArtifactBuildException(
        'macOS full replacement requires the Dart bytecode interpreter '
        'runtime policy.',
      );
    }
    await MacosEntitlementsValidator.assertBeforeBuild();
    final buildArgs = [
      ...argResults.forwardedArgs,
      ...extraBuildArgs,
    ];

    final macosBuildResult = await withInterpreterBaselineBuild(
      () async => artifactBuilder.buildMacos(
        codesign: argResults.appleCodesign,
        releaseSupplementDir: stageReleaseTfaFacts(platformSubdir: 'macos'),
        flavor: flavor,
        target: target,
        args: buildArgs,
        base64PublicKey: await getEncodedPublicKey(),
      ),
      buildArgs: buildArgs,
    );

    if (iosPatchRuntimeMode == open_patch.runtimeModeDartBytecodeInterpreter) {
      await buildInterpreterBytecodePatch(buildArgs);
    } else {
      await buildAppleElfAotSnapshot(
        appDillPath: macosBuildResult.kernelFile.path,
        outFilePath: _arm64AotOutputPath,
        genSnapshotArtifact: ShorebirdArtifact.genSnapshotMacosArm64,
        splitDebugInfoFileName: arm64SplitDebugInfoFileName,
      );

      if (!File(_arm64AotOutputPath).existsSync()) {
        throw CommandError(
          message: 'Failed to build the arm64 AOT snapshot.',
          hint: 'Re-run with --verbose to see the build output.',
          exitCode: ExitCode.software,
        );
      }

      await buildAppleElfAotSnapshot(
        appDillPath: macosBuildResult.kernelFile.path,
        outFilePath: _x64AotOutputPath,
        genSnapshotArtifact: ShorebirdArtifact.genSnapshotMacosX64,
        splitDebugInfoFileName: x64SplitDebugInfoFileName,
      );

      if (!File(_x64AotOutputPath).existsSync()) {
        throw CommandError(
          message: 'Failed to build the x64 AOT snapshot.',
          hint: 'Re-run with --verbose to see the build output.',
          exitCode: ExitCode.software,
        );
      }
    }

    // Copy the kernel file to the build directory so that it can be used
    // to generate a patch.
    macosBuildResult.kernelFile.copySync(appDillCopyPath);

    final appPath = artifactManager.getMacOSAppDirectory(flavor: flavor)!.path;
    final tempDir = await Directory.systemTemp.createTemp();
    final zippedApp = File(p.join(tempDir.path, '${p.basename(appPath)}.zip'));
    await ditto.archive(
      source: appPath,
      destination: zippedApp.path,
      // keepParent is false here in order to ensure the directory structure of
      // this zip file matches what will be provided to the [AppleArchiveDiffer]
      // (which uses package:archive to stream zip file contents).
    );
    return zippedApp;
  }

  @override
  Future<Map<Arch, PatchArtifactBundle>> createPatchArtifacts({
    required String appId,
    required int releaseId,
    required File releaseArtifact,
    Directory? supplementDirectory,
    String? releaseVersion,
  }) async {
    if (iosPatchRuntimeMode == open_patch.runtimeModeDartBytecodeInterpreter) {
      return createInterpreterPatchArtifacts(
        appId: appId,
        releaseVersion: releaseVersion,
        releaseId: releaseId,
        releaseArtifact: releaseArtifact,
      );
    }
    final unzipProgress = logger.progress('Extracting release artifact');
    // The extracted release is only needed while creating the diffs, which
    // are written elsewhere, so it is deleted afterwards.
    final releaseAppDirectory = Directory.systemTemp.createTempSync();
    try {
      await extractReleaseArtifact(
        zipFile: releaseArtifact,
        outputDirectory: releaseAppDirectory,
        releaseType: releaseType,
        progress: unzipProgress,
        useDitto: true,
      );
      unzipProgress.complete();

      final releaseArtifactFile = File(
        p.join(
          releaseAppDirectory.path,
          'Contents',
          'Frameworks',
          'App.framework',
          'App',
        ),
      );

      // A release built for one architecture (an Apple Silicon-only app)
      // has no slice for the other, and analyze_snapshot fails to load a
      // slice that isn't there. Devices of that architecture can't install
      // the release, so the patch has nothing to ship for it either. A
      // binary whose slices can't be read counts as universal.
      final releaseArchs =
          MachO.architectures(releaseArtifactFile) ??
          const {Arch.arm64, Arch.x86_64};

      final linkArm64 =
          releaseArchs.contains(Arch.arm64) &&
          releaseLinksArm64(supplementDirectory);
      if (linkArm64) {
        await linkPatch(
          releaseArtifactFile: releaseArtifactFile,
          releaseSupplementDir: supplementDirectory!,
          patchSupplementDir: shorebirdEnv.macosSupplementDirectory,
          aotFile: File(_arm64AotOutputPath),
          vmcodeFile: File(_arm64VmcodeOutputPath),
          genSnapshotArgs: appleGenSnapshotArgsFor(
            splitDebugInfoFileName: arm64SplitDebugInfoFileName,
          ),
          analyzeSnapshotArtifact: ShorebirdArtifact.analyzeSnapshotMacosArm64,
          genSnapshotArtifact: ShorebirdArtifact.genSnapshotMacosArm64,
        );
      }

      final patchArtifactPaths = {
        Arch.arm64: linkArm64 ? _arm64VmcodeOutputPath : _arm64AotOutputPath,
        Arch.x86_64: _x64AotOutputPath,
      };
      final createDiffProgress = logger.progress('Creating patch artifacts');
      final bundles = <Arch, PatchArtifactBundle>{};
      for (final arch in patchArtifactPaths.keys.where(releaseArchs.contains)) {
        bundles[arch] = await createDiffBundle(
          arch: arch,
          releaseArtifactPath: releaseArtifactFile.path,
          patchArtifactPath: patchArtifactPaths[arch]!,
          progress: createDiffProgress,
          podfileLockHash: shorebirdEnv.macosPodfileLockHash,
        );
      }
      createDiffProgress.complete();

      return bundles;
    } finally {
      releaseAppDirectory.deleteTemporarySync();
    }
  }

  @override
  Future<String> extractReleaseVersionFromArtifact(File artifact) async {
    final appPath = artifactManager.getMacOSAppDirectory(flavor: flavor)?.path;
    if (appPath == null) {
      throw CommandError(
        message: 'Unable to find the .app directory in the macOS build output.',
        hint: 'Re-run with --verbose to see the build output.',
        exitCode: ExitCode.software,
      );
    }

    return readReleaseVersionFromInfoPlist(
      File(p.join(appPath, 'Contents', 'Info.plist')),
      hint: passReleaseVersionHint,
    );
  }
}
