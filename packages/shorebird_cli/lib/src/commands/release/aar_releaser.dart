import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:io/io.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/build_preconditions.dart';
import 'package:shorebird_cli/src/commands/release/releaser.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_android_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// {@template aar_releaser}
/// Functions to create an aar release.
/// {@endtemplate}
class AarReleaser extends Releaser {
  /// {@macro aar_releaser}
  AarReleaser({
    required super.argResults,
    required super.flavor,
    required super.target,
  });

  /// The build number of the aar (1.0). Forwarded to the --build-number
  /// argument of the flutter build aar command.
  String get buildNumber => argResults['build-number'] as String;

  /// The architectures to build the aar for.
  Set<Arch> get architectures => AndroidArch.fromTargetPlatformArgs(
    argResults['target-platform'] as List<String>,
  );

  @override
  File get nativeSelectionPackage => File(
    ShorebirdAndroidArtifacts.aarArtifactPath(
      packageName: shorebirdEnv.androidPackageName!,
      buildNumber: buildNumber,
    ),
  );

  @override
  List<String> get nativeSelectionArches =>
      architectures.map((arch) => arch.arch).toList()..sort();

  @override
  ReleaseType get releaseType => ReleaseType.aar;

  @override
  String get supplementPlatformSubdir => 'android';

  @override
  String get supplementArtifactArch => 'aar_supplement';

  @override
  String get artifactDisplayName => 'Android archive';

  @override
  Future<void> assertPreconditions() async {
    await assertBuildPreconditions();
    assertAndroidPackageNameConfigured();
  }

  @override
  Future<void> assertArgsAreValid() async {
    if (!argResults.wasParsed('release-version')) {
      logger.err('Missing required argument: --release-version');
      throw ProcessExit(ExitCode.usage.code);
    }
  }

  @override
  Future<FileSystemEntity> buildReleaseArtifacts() async {
    await runReleaseBuild(
      (buildArgs, base64PublicKey) => artifactBuilder.buildAar(
        buildNumber: buildNumber,
        targetPlatforms: architectures,
        args: buildArgs,
        base64PublicKey: base64PublicKey,
      ),
    );

    // Copy release AAR to a new directory to avoid overwriting with
    // subsequent patch builds.
    final sourceLibraryDirectory = Directory(
      ShorebirdAndroidArtifacts.aarLibraryPath,
    );
    final targetLibraryDirectory = Directory(
      p.join(shorebirdEnv.getShorebirdProjectRoot()!.path, 'release'),
    );
    await copyPath(sourceLibraryDirectory.path, targetLibraryDirectory.path);

    return targetLibraryDirectory;
  }

  @override
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  }) async {
    return argResults['release-version'] as String;
  }

  @override
  Future<void> uploadReleaseArtifacts({
    required Release release,
    required String appId,
  }) async {
    final extractAarProgress = logger.progress('Creating artifacts');
    final extractedAarDir = await shorebirdAndroidArtifacts.extractAar(
      packageName: shorebirdEnv.androidPackageName!,
      buildNumber: buildNumber,
      unzipFn: extractFileToDisk,
    );
    extractAarProgress.complete();

    await codePushClientWrapper.createAndroidArchiveReleaseArtifacts(
      appId: appId,
      releaseId: release.id,
      platform: releaseType.releasePlatform,
      aarPath: ShorebirdAndroidArtifacts.aarArtifactPath(
        packageName: shorebirdEnv.androidPackageName!,
        buildNumber: buildNumber,
      ),
      extractedAarDir: extractedAarDir.path,
      architectures: architectures,
      signing: signing,
    );
  }

  @override
  String get postReleaseInstructions {
    final targetLibraryDirectory = Directory(
      p.join(shorebirdEnv.getShorebirdProjectRoot()!.path, 'release'),
    );
    final security = toolchainSecurity;
    if (security.profile.isHardened) {
      final toolchainHex = security.toolchainId!.substring('sha256:'.length);
      final sdkPath = shorebirdEnv.flutterDirectory.path
          .replaceAll(r'\', r'\\')
          .replaceAll("'", r"\'");
      final repoPath = p
          .join(
            '..',
            p.basename(shorebirdEnv.getShorebirdProjectRoot()!.path),
            p.relative(targetLibraryDirectory.path),
          )
          .replaceAll(r'\', r'\\')
          .replaceAll("'", r"\'");
      return '''

1. Add the AAR repository and the verified Flutter engine repositories to your
   app's settings.gradle. If you build on another host, set shorebirdFlutterSdk
   to its installation of the same Shorebird toolchain. The repository path
   assumes the Flutter module and host app are sibling directories.

${lightCyan.wrap('''
def shorebirdFlutterSdk = new File('$sdkPath')
apply from: new File(shorebirdFlutterSdk, 'packages/flutter_tools/gradle/shorebird_android_maven.gradle')
if (!gradle.ext.has('shorebirdAndroidMaven') ||
    gradle.ext.shorebirdAndroidMaven.releaseVersion != '1.0.0-sb.$toolchainHex') {
    throw new GradleException('Use the Shorebird Flutter SDK that built this AAR.')
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
        maven { url = uri('$repoPath') }
    }
}
''')}

2. Add the module to your app's build.gradle.

${lightCyan.wrap('''
dependencies {
    releaseImplementation '${shorebirdEnv.androidPackageName}:flutter_release:$buildNumber'
}''')}
''';
    }

    return '''

Your next steps:

1. Add the aar repo and Shorebird's maven url to your app's settings.gradle:

Note: The maven url needs to be a relative path from your settings.gradle file to the aar library. The code below assumes your Flutter module is in a sibling directory of your Android app.

${lightCyan.wrap('''
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
+       maven {
+           url '../${p.basename(shorebirdEnv.getShorebirdProjectRoot()!.path)}/${p.relative(targetLibraryDirectory.path)}'
+       }
+       maven {
-           url 'https://storage.googleapis.com/download.flutter.io'
+           url '${shorebirdEnv.downloadUrl}'
+       }
    }
}
''')}

2. Add this module as a dependency in your app's build.gradle:
${lightCyan.wrap('''
dependencies {
  // ...
  releaseImplementation '${shorebirdEnv.androidPackageName}:flutter_release:$buildNumber'
  // ...
}''')}
''';
  }
}
