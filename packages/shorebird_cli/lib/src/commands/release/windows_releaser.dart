import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:platform/platform.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/command_error.dart';
import 'package:shorebird_cli/src/commands/build_preconditions.dart';
import 'package:shorebird_cli/src/commands/release/releaser.dart';
import 'package:shorebird_cli/src/doctor.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/platform/desktop_architecture.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_artifact_source.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// {@template windows_releaser}
/// Functions to create a Windows release.
/// {@endtemplate}
class WindowsReleaser extends Releaser {
  /// {@macro windows_releaser}
  WindowsReleaser({
    required super.argResults,
    required super.flavor,
    required super.target,
  });

  @override
  FileSystemEntity get nativeSelectionPackage =>
      artifactManager.getWindowsReleaseDirectory();
  @override
  List<String> get nativeSelectionArches => [
    DesktopArchitecture.native('windows').arch,
  ];

  @override
  ReleaseType get releaseType => ReleaseType.windows;

  @override
  String get supplementPlatformSubdir => 'windows';

  @override
  String get supplementArtifactArch =>
      windowsSupplementArtifactArch(DesktopArchitecture.native('windows'));

  @override
  Version get minimumFlutterVersion =>
      DesktopArchitecture.native('windows') == Arch.arm64
      ? minimumSupportedWindowsArm64FlutterVersion
      : super.minimumFlutterVersion;

  /// A release built on one architecture can take the other's build: an app
  /// shipped for x64 and arm64 is released once on each kind of machine.
  @override
  Future<bool> addsToActiveRelease(Release release) async {
    if (release.selectionProtocol >= 2) return false;
    final existing = await codePushClientWrapper.maybeGetReleaseArtifact(
      appId: release.appId,
      releaseId: release.id,
      arch: windowsReleaseArtifactArch(DesktopArchitecture.native('windows')),
      platform: releaseType.releasePlatform,
    );
    return existing == null;
  }

  @override
  String get manifestNameSuffix =>
      DesktopArchitecture.native('windows') == Arch.arm64 ? 'arm64' : 'x64';

  @override
  String get artifactDisplayName => 'Windows app';

  @override
  Future<void> assertArgsAreValid() async {
    assertReleaseVersionFlagNotProvided();
    if (argResults.wasParsed('target-platform')) {
      throw ArtifactBuildException(
        '--target-platform is an Android release option. Desktop releases '
        'use the native Dart SDK architecture; cross compilation is '
        'unsupported.',
      );
    }
  }

  @override
  Future<void> assertPreconditions() => assertBuildPreconditions(
    validators: doctor.windowsCommandValidators,
    supportedOperatingSystems: {NativePlatform.windows},
  );

  @override
  Future<FileSystemEntity> buildReleaseArtifacts() async {
    return runReleaseBuild(
      (buildArgs, base64PublicKey) => artifactBuilder.buildWindowsApp(
        target: target,
        args: buildArgs,
        base64PublicKey: base64PublicKey,
      ),
    );
  }

  @override
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  }) async {
    try {
      final executable = windows.findExecutable(
        releaseDirectory: releaseArtifactRoot as Directory,
        projectName: shorebirdEnv.getPubspecYaml()!.name,
      );
      return await powershell.getProductVersion(executable);
    } on Exception catch (error) {
      throw CommandError(
        message:
            'Unable to read the release version from the Windows app: $error',
        hint: 'Re-run with --verbose to see the build output.',
        exitCode: ExitCode.software,
      );
    }
  }

  @override
  Future<List<ReleaseArtifactSource>> releaseArtifactSources() async {
    final releaseDir = artifactManager.getWindowsReleaseDirectory();

    if (!releaseDir.existsSync()) {
      throw CommandError(
        message: 'No release directory found at ${releaseDir.path}.',
        hint: 'Re-run with --verbose to see the build output.',
        exitCode: ExitCode.software,
      );
    }

    DesktopArchitecture.validateBinary(
      File(p.join(releaseDir.path, 'data', 'app.so')),
      DesktopArchitecture.native('windows'),
    );
    return [
      ReleaseArtifactSource(
        path: releaseDir.absolute.path,
        packaging: ReleaseArtifactPackaging.zip,
        name: 'Windows release (exe)',
        arch: windowsReleaseArtifactArch(DesktopArchitecture.native('windows')),
        platform: ReleasePlatform.windows,
        canSideload: true,
      ),
    ];
  }

  @override
  String get postReleaseInstructions =>
      '''

Windows executable created at ${artifactManager.getWindowsReleaseDirectory().path}.
''';
}
