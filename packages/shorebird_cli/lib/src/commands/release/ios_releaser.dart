import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/command_error.dart';
import 'package:shorebird_cli/src/commands/apple_build_helpers.dart';
import 'package:shorebird_cli/src/commands/patch/apple_patcher_mixin.dart';
import 'package:shorebird_cli/src/commands/release/apple_releaser_mixin.dart';
import 'package:shorebird_cli/src/commands/release/releaser.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/doctor.dart';
import 'package:shorebird_cli/src/executables/ios_linker.dart';
import 'package:shorebird_cli/src/extensions/arg_results.dart';
import 'package:shorebird_cli/src/ios_aot_link.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform/apple/apple.dart';
import 'package:shorebird_cli/src/release_artifact_source.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/split_debug_info.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_cli/src/validators/validators.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// {@template ios_releaser}
/// Functions to build and publish an iOS release.
/// {@endtemplate}
class IosReleaser extends Releaser with AppleReleaserMixin {
  /// {@macro ios_releaser}
  IosReleaser({
    required super.argResults,
    required super.flavor,
    required super.target,
  });

  @override
  ReleaseType get releaseType => ReleaseType.ios;

  @override
  String get supplementPlatformSubdir => 'ios';

  @override
  String get supplementArtifactArch => 'ios_supplement';

  @override
  String get artifactDisplayName => 'iOS app';

  @override
  List<Validator> get applePlatformValidators => doctor.iosCommandValidators;

  /// The kernel the `aot-link` release build produced.
  @visibleForTesting
  File? aotLinkKernel;
  Directory? _aotLinkSupplement;

  /// The original sidecar for verification of the signed distribution IPA.
  String? get aotLinkBase => _aotLinkSupplement == null
      ? null
      : p.join(
          _aotLinkSupplement!.absolute.path,
          AotLinkSupplement.linkFileName,
        );

  /// Whether this release uses the iOS `aot-link` profile.
  bool get usesAotLink {
    try {
      return iosAotLinkSelected();
    } on AotLinkConfigurationException catch (error) {
      logger.err('$error');
      throw ProcessExit(ExitCode.usage.code);
    }
  }

  /// The `--aot-link-dd-max-bytes` threshold, or 0 (DD off, the default).
  int get aotLinkDdMaxBytes {
    final raw =
        argResults.options.contains(
          CommonArguments.aotLinkDdMaxBytesArg.name,
        )
        ? argResults[CommonArguments.aotLinkDdMaxBytesArg.name] as String?
        : null;
    if (raw == null) return 0;
    final value = int.tryParse(raw);
    if (value == null || value < 0) {
      logger.err(
        '--${CommonArguments.aotLinkDdMaxBytesArg.name} must be a '
        'non-negative integer (got $raw).',
      );
      throw ProcessExit(ExitCode.usage.code);
    }
    return value;
  }

  @override
  Future<void> assertArgsAreValid() async {
    assertReleaseVersionFlagNotProvided();
    argResults.assertValidExportOptionsPlistArg();
    if (!usesAotLink) return;
    if (useObfuscation) {
      logger.err(
        'The ios-aot-link profile does not support --obfuscate: link keys '
        'are recorded before obfuscation.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }
    if (shorebirdEnv.getShorebirdYaml()?.selectionProtocol == 2) {
      logger.err(
        'The ios-aot-link profile does not support selection_protocol: 2.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }
    if (!argResults.patchSigningEnabled ||
        shorebirdEnv.getShorebirdYaml()?.patchVerification ==
            PatchVerification.installOnly) {
      logger.err(
        'ios-aot-link patches run downloaded code, so the release must verify '
        'them: remove --no-patch-signing and patch_verification: '
        'install_only.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }
    if (selectionProtocol == 3) {
      final problem = productionAotLinkProblem(
        shorebirdEnv.getShorebirdYaml()!,
        argResults.rest,
      );
      // Staging verifies the archive and leaves a draft. Only finalization
      // with a verified distribution IPA can authorize that draft.
      final unsignedDraft =
          argResults.wasParsed('stage-only') &&
          argResults['stage-only'] == true &&
          !argResults.wasParsed('final-host') &&
          !argResults.wasParsed('authority-envelope') &&
          !argResults.wasParsed('authority-work-dir');
      if (problem != null || (!argResults.appleCodesign && !unsignedDraft)) {
        logger.err(
          problem ??
              'ios-aot-link requires a signed distribution IPA. To stage an '
                  'unsigned build, use --stage-only without approval options.',
        );
        throw ProcessExit(ExitCode.usage.code);
      }
    } else if (iosLinker.toolPath == null) {
      logger.err(
        'The ios-aot-link profile needs the ios_linker tool: set '
        '$iosLinkerEnvVar to its .dart/.dill path or executable.',
      );
      throw ProcessExit(ExitCode.usage.code);
    }
  }

  @override
  Future<FileSystemEntity> buildReleaseArtifacts() async {
    if (!argResults.appleCodesign) {
      logger
        ..info(
          '''Building for device with codesigning disabled. You will have to manually codesign before deploying to device.''',
        )
        ..warn(
          '''shorebird preview will not work for releases created with "--no-codesign". However, you can still preview your app by signing the generated .xcarchive in Xcode.''',
        )
        ..warn(
          '''
When you distribute the .xcarchive in Xcode, you MUST uncheck "Manage Version and Build Number" in the Distribute App dialog.

If left checked, Xcode will rewrite the build number in the uploaded IPA, so the version that ships to App Store Connect will not match the version Shorebird recorded for this release. Patches will then fail to apply.''',
        );
    }

    String? splitDebugInfo;
    final aotLink = usesAotLink;
    final aotLinkDd = aotLink ? aotLinkDdMaxBytes : 0;
    if (aotLink && selectionProtocol == 3) await iosLinker.prepareManaged();
    final build = await runReleaseBuild((buildArgs, base64PublicKey) async {
      splitDebugInfo = splitDebugInfoDirectory(buildArgs);
      // Other profiles leave the build environment alone.
      final previous = aotLink
          ? artifactBuilder.iosInterpreterBuildEnvironment
          : null;
      if (previous != null) {
        // The profile's own DD switch (off by default); the legacy
        // --dd-max-bytes default of 10000 does not apply.
        artifactBuilder.iosInterpreterBuildEnvironment = {
          ...previous,
          AotLinkEnvironment.tool: iosLinker.requireToolPath(),
          if (selectionProtocol == 3)
            'SHOREBIRD_AOT_PATCH_APP_BUILD_ID': shorebirdEnv
                .getShorebirdYaml()!
                .aotPatchAppBuildId!,
          if (aotLinkDd > 0) ...{
            AotLinkEnvironment.ddMaxBytes: '$aotLinkDd',
            AotLinkEnvironment.ddPackages: appOwnPackages(projectRoot).join(
              ',',
            ),
          },
        };
      }
      try {
        return await artifactBuilder.buildIpa(
          codesign: argResults.appleCodesign,
          flavor: flavor,
          target: target,
          args: buildArgs,
          base64PublicKey: base64PublicKey,
          ddMaxBytes: aotLink ? null : ddMaxBytes,
          applyLegacyDdDefault: !aotLink,
        );
      } finally {
        if (previous != null) {
          artifactBuilder.iosInterpreterBuildEnvironment = previous;
        }
      }
    });
    if (aotLink) aotLinkKernel = build.kernelFile;
    if (splitDebugInfo != null) warnIfDebugSymbolsHaveNoDwarf(splitDebugInfo!);

    final xcarchiveDirectory = artifactManager.getXcarchiveDirectory();
    if (xcarchiveDirectory == null) {
      throw CommandError(
        message:
            'Unable to find the .xcarchive directory in the iOS build '
            'output.',
        hint: 'Re-run with --verbose to see the build output.',
        exitCode: ExitCode.software,
      );
    }

    final appDirectory = artifactManager.getIosAppDirectory(
      xcarchiveDirectory: xcarchiveDirectory,
    );

    if (appDirectory == null) {
      throw CommandError(
        message: 'Unable to find the .app directory in the .xcarchive.',
        hint: 'Re-run with --verbose to see the build output.',
        exitCode: ExitCode.software,
      );
    }

    // Surface mismatched app extension versions here rather than letting the
    // user discover them via an App Store Connect rejection days later.
    // See https://github.com/tony-cloud/shorebird/issues/1956.
    final versionMismatches = findAppExtensionVersionMismatches(
      appDirectory: appDirectory,
    );
    if (versionMismatches.isNotEmpty) {
      logger.warn(appExtensionVersionMismatchWarning(versionMismatches));
    }

    // When code signing is requested (the default), `flutter build ipa` is
    // expected to export a signed .ipa. Flutter treats the export step as
    // optional and exits 0 even when it fails (e.g. no signing certificate),
    // so we must verify the .ipa was actually produced. Otherwise we would
    // report a successful release and point the user at an .ipa that does not
    // exist. See https://github.com/tony-cloud/shorebird/issues/3807.
    if (argResults.appleCodesign && artifactManager.getIpa() == null) {
      throw CommandError(
        message:
            '`flutter build ipa` exported no .ipa, usually because code '
            'signing failed. The build output above has the cause.',
        hint:
            'To sign the .xcarchive in Xcode instead, release it unsigned. '
            'Run: shorebird release ios --no-codesign',
        exitCode: ExitCode.software,
      );
    }

    _aotLinkSupplement = aotLink ? await assembleAotLinkSupplement() : null;
    return xcarchiveDirectory;
  }

  /// Warns when the `--split-debug-info` dSYM in [directory] has no
  /// `__debug_info`. It is still a valid dSYM with a matching UUID, so symbol
  /// uploads succeed, but Dart frames in crash reports have no names.
  ///
  /// Xcode 27's linker writes no debug map for Dart's snapshot on Flutter
  /// versions whose Dart emits an empty `DW_AT_comp_dir`, so dsymutil makes
  /// a dSYM with no DWARF. See
  /// https://github.com/shorebirdtech/shorebird/issues/4270.
  @visibleForTesting
  void warnIfDebugSymbolsHaveNoDwarf(String directory) {
    final symbolsFile = File(
      p.join(
        projectRoot.path,
        directory,
        ApplePatcherMixin.splitDebugInfoFileName,
      ),
    );
    // Flutter versions before the Mach-O dSYM write an ELF here, which
    // debugInfoSize returns null for.
    if (!symbolsFile.existsSync()) return;
    if (MachO.debugInfoSize(symbolsFile) != 0) return;
    logger.warn(
      '''
${p.relative(symbolsFile.path, from: projectRoot.path)} has no Dart debug info (no __debug_info section), so Dart frames in this release's crash reports will have no function names.

The likely cause is Xcode 27's linker with a Flutter version that doesn't support it yet. To get Dart symbols, run `flutter clean` and build the release with Xcode 26. https://github.com/shorebirdtech/shorebird/issues/4270 tracks the fix.''',
    );
  }

  @override
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  }) async => readReleaseVersionFromInfoPlist(
    File(p.join(releaseArtifactRoot.path, 'Info.plist')),
    hint: 'Re-run with --verbose to see the build output.',
  );

  @override
  Future<List<ReleaseArtifactSource>> releaseArtifactSources() async {
    final xcarchiveDirectory = artifactManager.getXcarchiveDirectory()!;
    final podfileLockHash = shorebirdEnv.iosPodfileLockHash;
    return [
      // Protocol 3 verifies every packaged loader, including dylibs.
      ReleaseArtifactSource(
        path: xcarchiveDirectory.absolute.path,
        packaging: selectionProtocol == 3
            ? ReleaseArtifactPackaging.ditto
            : ReleaseArtifactPackaging.xcarchive,
        name: 'xcarchive',
        arch: 'xcarchive',
        platform: ReleasePlatform.ios,
        canSideload: false,
        podfileLockHash: podfileLockHash,
      ),
      ReleaseArtifactSource(
        path: artifactManager
            .getIosAppDirectory(xcarchiveDirectory: xcarchiveDirectory)!
            .absolute
            .path,
        packaging: ReleaseArtifactPackaging.zip,
        name: 'runner.app',
        arch: 'runner',
        platform: ReleasePlatform.ios,
        canSideload: argResults.appleCodesign,
        podfileLockHash: podfileLockHash,
      ),
    ];
  }

  @override
  Directory? assembleSupplementDirectory() =>
      _aotLinkSupplement ?? super.assembleSupplementDirectory();

  /// Assembles the `aot-link` supplement in a fresh directory next to (never
  /// inside) the build outputs: the sidecar and optional DD targets
  /// flutter_tools wrote, the release kernel, the release `App.framework/App`
  /// as built (before App Store processing), and a manifest recording each
  /// file's SHA-256, the compiler identity and the release text hash.
  Future<Directory> assembleAotLinkSupplement() async {
    final built = Directory(
      p.join(projectRoot.path, 'build', supplementPlatformSubdir, 'shorebird'),
    );
    final link = File(p.join(built.path, AotLinkSupplement.linkFileName));
    final dd = File(p.join(built.path, AotLinkSupplement.ddFileName));
    final ddMaxBytes = aotLinkDdMaxBytes;
    final kernel = aotLinkKernel;
    final appDirectory = artifactManager.getIosAppDirectory(
      xcarchiveDirectory: artifactManager.getXcarchiveDirectory()!,
    );
    final binary = appDirectory == null
        ? null
        : File(p.join(appDirectory.path, 'Frameworks', 'App.framework', 'App'));
    final problems = [
      if (!link.existsSync())
        '${link.path} was not written (engine too old for ios-aot-link?)',
      if (ddMaxBytes > 0 && !dd.existsSync()) '${dd.path} was not written',
      if (ddMaxBytes == 0 && dd.existsSync()) '${dd.path} is stale',
      if (kernel == null || !kernel.existsSync())
        'the release kernel is missing',
      if (binary == null || !binary.existsSync())
        'the release App.framework/App is missing',
    ];
    if (problems.isNotEmpty) {
      logger.err(
        'Cannot create the ios-aot-link release supplement:\n'
        '${problems.map((e) => '  $e').join('\n')}',
      );
      throw ProcessExit(ExitCode.software.code);
    }

    final directory = Directory(
      p.join(projectRoot.path, 'build', supplementPlatformSubdir, 'aot_link'),
    );
    if (directory.existsSync()) directory.deleteSync(recursive: true);
    directory.createSync(recursive: true);
    link.copySync(p.join(directory.path, AotLinkSupplement.linkFileName));
    if (ddMaxBytes > 0) {
      dd.copySync(p.join(directory.path, AotLinkSupplement.ddFileName));
    }
    kernel!.copySync(p.join(directory.path, AotLinkSupplement.kernelFileName));
    final copiedBinary = binary!.copySync(
      p.join(directory.path, AotLinkSupplement.releaseBinaryFileName),
    );
    try {
      final info = await iosLinker.info(
        base: copiedBinary.path,
        baseLink: p.join(directory.path, AotLinkSupplement.linkFileName),
      );
      AotLinkSupplement.write(
        directory,
        releaseTextSha256: info.textSha256,
        textImageSize: info.textSize,
        ddMaxBytes: ddMaxBytes,
        ddPackages: ddMaxBytes > 0 ? appOwnPackages(projectRoot) : const [],
      );
    } on IosLinkerException catch (error) {
      logger.err('Cannot read the release App.framework/App: $error');
      throw ProcessExit(ExitCode.software.code);
    } on AotLinkSupplementException catch (error) {
      logger.err('$error');
      throw ProcessExit(ExitCode.software.code);
    }
    return directory;
  }

  @override
  void stampSupplement(
    Directory directory,
    int releaseId,
    String releaseVersion,
  ) {
    if (!usesAotLink) {
      return super.stampSupplement(directory, releaseId, releaseVersion);
    }
    AotLinkSupplement.stamp(
      directory,
      releaseId: releaseId,
      appBuildId: releaseVersion,
    );
  }

  @override
  String get postReleaseInstructions {
    final relativeArchivePath = p.relative(
      artifactManager.getXcarchiveDirectory()!.path,
    );
    if (argResults.appleCodesign) {
      const ipaSearchString = 'build/ios/ipa/*.ipa';
      return '''

Your next step is to upload your app to App Store Connect.

To upload to the App Store, do one of the following:
    1. Open ${lightCyan.wrap(relativeArchivePath)} in Xcode and use the "Distribute App" flow.
    2. Drag and drop the ${lightCyan.wrap(ipaSearchString)} bundle into the Apple Transporter macOS app (https://apps.apple.com/us/app/transporter/id1450874784).
    3. Run ${lightCyan.wrap('xcrun altool --upload-app --type ios -f $ipaSearchString --apiKey your_api_key --apiIssuer your_issuer_id')}.
       See "man altool" for details about how to authenticate with the App Store Connect API key.
''';
    } else {
      return '''

Your next step is to submit the archive at ${lightCyan.wrap(relativeArchivePath)} to the App Store using Xcode.

You can open the archive in Xcode by running:
    ${lightCyan.wrap('open $relativeArchivePath')}

${styleBold.wrap('Make sure to uncheck "Manage Version and Build Number" in the Distribute App dialog.')}
If left checked, Xcode will rewrite the build number in the uploaded IPA, so the version that ships will not match the one Shorebird recorded for this release, and patches will fail to apply.
''';
    }
  }
}
