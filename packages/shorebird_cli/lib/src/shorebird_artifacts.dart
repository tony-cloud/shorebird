// Allowing one member abstracts for consistency/namespace/ease of testing.
// ignore_for_file: one_member_abstracts

import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_apple_boot_mount.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// All Shorebird artifacts used explicitly by Shorebird.
enum ShorebirdArtifact {
  /// The iOS analyze_snapshot executable.
  analyzeSnapshotIos,

  /// The macOS analyze_snapshot executable that reads arm64 snapshots.
  analyzeSnapshotMacosArm64,

  /// The macOS analyze_snapshot executable that reads x64 snapshots.
  analyzeSnapshotMacosX64,

  /// The aot_tools executable or kernel file.
  aotTools,

  /// The gen_snapshot executable for iOS.
  genSnapshotIos,

  /// The exact device Flutter engine executable selected for iOS release.
  iosEngineBinary,

  /// The selected native desktop engine for a full-replacement build.
  macosEngineBinary,

  /// The ARM64 full-replacement snapshot compiler selected by Flutter.
  genSnapshotMacosFullReplacementArm64,

  /// The same x64 compiler selected by Flutter LocalEngineArtifacts.
  genSnapshotMacosFullReplacementX64,

  /// The gen_snapshot executable for macOS that creates arm64 snapshots.
  genSnapshotMacosArm64,

  /// The gen_snapshot executable for macOS that creates x64 snapshots.
  genSnapshotMacosX64,

  /// The host dartaotruntime executable.
  dartAotRuntime,

  /// The host dart2bytecode snapshot.
  dart2BytecodeSnapshot,

  /// The Flutter product platform dill used to compile Flutter bytecode.
  flutterProductPlatformDill,
}

/// A reference to a [ShorebirdArtifacts] instance.
final shorebirdArtifactsRef = create<ShorebirdArtifacts>(
  ShorebirdCachedArtifacts.new,
);

/// The [ShorebirdArtifacts] instance available in the current zone.
ShorebirdArtifacts get shorebirdArtifacts => read(shorebirdArtifactsRef);

/// Selects the patch executable for the current host.
Future<String> resolvePatchExecutable() async {
  if (!toolchainSecurity.profile.isHardened) {
    return PatchArtifact(cache: cache, platform: platform).file.path;
  }
  return _resolveSignedTool('patch');
}

/// Resolves the linker only from the protected iOS production catalog.
Future<String> resolveManagedIosLinker() async {
  if (toolchainSecurity.profile != SecurityProfile.hardened ||
      toolchainSecurity.developmentExceptions ||
      !shorebirdEnv.hasProtectedIosAotLink ||
      platform.environment.containsKey('SHOREBIRD_IOS_LINKER')) {
    throw const CacheUpdateFailure(
      'ios-aot-link requires the protected iOS ARM64 toolchain. '
      'Unset SHOREBIRD_IOS_LINKER.',
      retryable: false,
    );
  }
  return _resolveSignedTool('ios-linker');
}

/// Resolves [artifact] before the CLI executes it or passes it to a tool.
Future<String> resolveShorebirdArtifactPath(ShorebirdArtifact artifact) async {
  if (!toolchainSecurity.profile.isHardened) {
    return shorebirdArtifacts.getArtifactPath(artifact: artifact);
  }
  final (name, target, executable) = switch (artifact) {
    ShorebirdArtifact.analyzeSnapshotIos => (
      'ios-analyze-snapshot',
      null,
      true,
    ),
    ShorebirdArtifact.analyzeSnapshotMacosArm64 => (
      'analyze-snapshot-macos',
      'arm64',
      true,
    ),
    ShorebirdArtifact.analyzeSnapshotMacosX64 => (
      'analyze-snapshot-macos',
      'x64',
      true,
    ),
    ShorebirdArtifact.aotTools => ('aot-tools', null, false),
    ShorebirdArtifact.genSnapshotIos => ('ios-gen-snapshot', null, true),
    ShorebirdArtifact.iosEngineBinary => ('ios-engine', null, false),
    ShorebirdArtifact.genSnapshotMacosArm64 => (
      'macos-gen-snapshot',
      'arm64',
      true,
    ),
    ShorebirdArtifact.genSnapshotMacosX64 => (
      'macos-gen-snapshot',
      'x64',
      true,
    ),
    ShorebirdArtifact.dartAotRuntime => ('dart-aot-runtime', null, true),
    ShorebirdArtifact.dart2BytecodeSnapshot => ('dart2bytecode', null, false),
    ShorebirdArtifact.flutterProductPlatformDill => (
      'flutter-product-platform-dill',
      null,
      false,
    ),
    ShorebirdArtifact.macosEngineBinary
        when shorebirdEnv.hasProtectedMacosInterpreter =>
      (
        'macos-full-engine',
        'arm64',
        false,
      ),
    ShorebirdArtifact.genSnapshotMacosFullReplacementArm64
        when shorebirdEnv.hasProtectedMacosInterpreter =>
      (
        'macos-full-gen-snapshot',
        'arm64',
        true,
      ),
    ShorebirdArtifact.macosEngineBinary ||
    ShorebirdArtifact.genSnapshotMacosFullReplacementArm64 ||
    ShorebirdArtifact.genSnapshotMacosFullReplacementX64 =>
      throw const CacheUpdateFailure(
        'macOS full replacement requires the protected ARM64 '
        'interpreter installation.',
        retryable: false,
      ),
  };
  return _resolveSignedTool(name, target: target, executable: executable);
}

Future<String> _resolveSignedTool(
  String name, {
  String? target,
  bool executable = true,
}) async {
  Never fail(String reason) => throw CacheUpdateFailure(
    'Could not verify Shorebird tool $name: $reason',
    retryable: false,
  );

  final expectedToolchain = toolchainSecurity.toolchainId;
  final expectedCatalog = shorebirdEnv.artifactCatalogSha256;
  if (expectedToolchain == null || expectedCatalog == null) {
    fail('the installed distribution has no toolchain and catalog pins.');
  }
  if (engineConfig.localEngine != null) {
    fail('the signed toolchain requires the pinned Flutter engine.');
  }
  final host = switch (abi.current) {
    Abi.macosArm64 => 'darwin-arm64',
    Abi.macosX64 => 'darwin-x64',
    Abi.linuxArm64 => 'linux-arm64',
    Abi.linuxX64 => 'linux-x64',
    Abi.windowsArm64 => 'windows-arm64',
    Abi.windowsX64 => 'windows-x64',
    _ => fail('the current Dart host is unsupported.'),
  };
  final apple = shorebirdEnv.appleBuildState != null;
  final signedApple =
      apple && shorebirdSignedAppleClaimed(shorebirdEnv.shorebirdRoot.path);
  final offline = switch (platform.environment['SHOREBIRD_ARTIFACT_OFFLINE']) {
    '1' || 'true' => true,
    _ => false,
  };
  final ShorebirdProcessResult result;
  try {
    // ShorebirdProcess dispatches Flutter through the selected installation.
    result = await process.run(
      'flutter',
      [
        '--no-version-check',
        shorebirdResolveArtifactsCommand,
        '--tool',
        name,
        '--host',
        host,
        if (target != null) ...['--target', target],
        if (signedApple || offline) '--offline',
      ],
      runInShell: false,
    );
  } on ProcessException {
    fail('unable to start the pinned Flutter resolver.');
  }
  if (result.exitCode != 0) {
    final details = '${result.stderr}'.trim();
    fail(
      'Flutter exited with code ${result.exitCode}.'
      '${details.isEmpty ? '' : '\n$details'}',
    );
  }
  final Object? report;
  try {
    report = decodeJsonWithoutDuplicateKeys('${result.stdout}');
  } on FormatException {
    fail('expected a single JSON report with unique fields from Flutter.');
  }
  if (report is! Map<String, Object?> ||
      report.length != 6 ||
      report['toolchain_id'] != expectedToolchain ||
      report['catalog_sha256'] != expectedCatalog ||
      report['host'] != host) {
    fail(
      'the resolver report does not match the installed toolchain, '
      'catalog and host.',
    );
  }
  final path = report['path'];
  final digest = report['sha256'];
  final size = report['size'];
  if (path is! String ||
      !p.isAbsolute(path) ||
      digest is! String ||
      !_sha256Hex.hasMatch(digest) ||
      size is! int ||
      size <= 0) {
    fail('the resolver report contains invalid file metadata.');
  }

  final flutterRoot = shorebirdEnv.flutterDirectory;
  final file = File(path);
  if (name == 'ios-linker' && (!apple || host != 'darwin-arm64')) {
    fail('the linker must come from the protected iOS ARM64 installation.');
  }
  final root = apple && name == 'patch'
      ? shorebirdEnv.shorebirdRoot
      : flutterRoot;
  if (apple) {
    const release = 'bin/cache/artifacts/engine/darwin-x64-release';
    const ios = 'bin/cache/artifacts/engine/ios-release';
    final member = switch (name) {
      'ios-linker' when shorebirdEnv.hasProtectedIosAotLink =>
        '$ios/ios_linker',
      'ios-engine' when shorebirdEnv.hasProtectedIosAotLink =>
        '$ios/Flutter.xcframework/ios-arm64/Flutter.framework/Flutter',
      'ios-gen-snapshot' when shorebirdEnv.hasProtectedIosAotLink =>
        '$ios/gen_snapshot_arm64',
      'ios-analyze-snapshot' when shorebirdEnv.hasProtectedIosAotLink =>
        '$ios/analyze_snapshot_arm64',
      'patch' => 'bin/internal/tools/patch/patch',
      'macos-full-engine'
          when target == 'arm64' && shorebirdEnv.hasProtectedMacosInterpreter =>
        '$release/FlutterMacOS.xcframework/macos-arm64/'
            'FlutterMacOS.framework/Versions/A/FlutterMacOS',
      'macos-full-gen-snapshot'
          when target == 'arm64' && shorebirdEnv.hasProtectedMacosInterpreter =>
        '$release/gen_snapshot_arm64',
      'analyze-snapshot-macos'
          when target == 'arm64' && shorebirdEnv.hasProtectedMacosInterpreter =>
        '$release/analyze_snapshot_arm64',
      'dart-aot-runtime' => 'bin/cache/dart-sdk/bin/dartaotruntime',
      'dart2bytecode' =>
        'bin/cache/dart-sdk/bin/snapshots/dart2bytecode.dart.snapshot',
      'flutter-product-platform-dill' =>
        'bin/cache/artifacts/engine/common/'
            'flutter_patched_sdk_product/platform_strong.dill',
      _ => fail('the tool is unavailable in the protected Apple installation.'),
    };
    if (!p.equals(path, p.join(root.path, member))) {
      fail('the resolver path differs from the protected Apple tool path.');
    }
    if (signedApple) {
      final image = shorebirdEnv.hasProtectedIosAotLink
          ? ShorebirdSignedApple.ios
          : shorebirdEnv.hasProtectedMacosInterpreter
          ? ShorebirdSignedApple.macos
          : fail('the tool requires a protected Apple scope.');
      if (!shorebirdSignedAppleValid(shorebirdEnv.shorebirdRoot.path, [
        path,
      ], image)) {
        fail('the signed Apple tool failed installation verification.');
      }
    } else if (!shorebirdAppleMountsValid(shorebirdEnv.shorebirdRoot.path, [
      path,
    ])) {
      fail('the protected Apple tool must be on the boot Data volume.');
    }
  }
  try {
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.file ||
        !p.isWithin(
          await root.resolveSymbolicLinks(),
          await file.resolveSymbolicLinks(),
        )) {
      fail(
        'the resolver path is outside the selected Flutter installation '
        'or is not a regular file.',
      );
    }
    final stat = file.statSync();
    if (stat.size != size ||
        (executable && !platform.isWindows && (stat.mode & 0x49) == 0) ||
        (await sha256.bind(file.openRead()).first).toString() != digest) {
      fail('the installed file does not match the verified file metadata.');
    }
  } on FileSystemException {
    fail('the resolved file could not be read.');
  }
  return file.path;
}

final _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// {@template shorebird_artifacts}
/// A class that provides access to Shorebird artifacts.
/// {@endtemplate}
abstract class ShorebirdArtifacts {
  /// Returns the development or legacy path to the given [artifact].
  ///
  /// Use [resolveShorebirdArtifactPath] before consuming a toolchain artifact.
  String getArtifactPath({required ShorebirdArtifact artifact});
}

/// Which optional Shorebird artifacts the current engine publishes.
extension PublishedShorebirdArtifacts on ShorebirdArtifacts {
  /// The path to [artifact], or null when the current engine doesn't
  /// publish it.
  String? publishedArtifactPath(ShorebirdArtifact artifact) {
    final path = getArtifactPath(artifact: artifact);
    return File(path).existsSync() ? path : null;
  }

  /// Whether patches to a macOS release built with the current engine still
  /// install after the app is re-signed.
  ///
  /// Engines that publish the macOS analyze_snapshot executables apply
  /// patches to just the Dart snapshot regions of the installed binary, which
  /// re-signing doesn't change. Older engines apply patches to the whole
  /// binary.
  bool get macosPatchesSurviveResigning => [
    ShorebirdArtifact.analyzeSnapshotMacosArm64,
    ShorebirdArtifact.analyzeSnapshotMacosX64,
  ].every((artifact) => publishedArtifactPath(artifact) != null);
}

/// {@template shorebird_cached_artifacts}
/// A class that provides access to cached Shorebird artifacts.
/// {@endtemplate}
class ShorebirdCachedArtifacts implements ShorebirdArtifacts {
  /// {@macro shorebird_cached_artifacts}
  const ShorebirdCachedArtifacts();

  @override
  String getArtifactPath({required ShorebirdArtifact artifact}) {
    switch (artifact) {
      case ShorebirdArtifact.analyzeSnapshotIos:
        return _analyzeSnapshotIosFile.path;
      case ShorebirdArtifact.analyzeSnapshotMacosArm64:
        return _analyzeSnapshotMacosFile('arm64').path;
      case ShorebirdArtifact.analyzeSnapshotMacosX64:
        return _analyzeSnapshotMacosFile('x64').path;
      case ShorebirdArtifact.aotTools:
        return _aotToolsFile.path;
      case ShorebirdArtifact.genSnapshotIos:
        return _genSnapshotIosFile.path;
      case ShorebirdArtifact.iosEngineBinary:
        return _iosEngineBinaryFile.path;
      case ShorebirdArtifact.macosEngineBinary:
      case ShorebirdArtifact.genSnapshotMacosFullReplacementArm64:
      case ShorebirdArtifact.genSnapshotMacosFullReplacementX64:
        throw StateError(
          'Hosted macOS full replacement has no trusted capability artifact',
        );
      case ShorebirdArtifact.genSnapshotMacosArm64:
        return _genSnapshotMacOsArm64File.path;
      case ShorebirdArtifact.genSnapshotMacosX64:
        return _genSnapshotMacOsX64File.path;
      case ShorebirdArtifact.dartAotRuntime:
        return _dartAotRuntimeFile.path;
      case ShorebirdArtifact.dart2BytecodeSnapshot:
        return _dart2BytecodeSnapshotFile.path;
      case ShorebirdArtifact.flutterProductPlatformDill:
        return _flutterProductPlatformDillFile.path;
    }
  }

  File get _analyzeSnapshotIosFile {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'ios-release',
        'analyze_snapshot_arm64',
      ),
    );
  }

  File _analyzeSnapshotMacosFile(String targetArch) {
    final fileName = AnalyzeSnapshotMacosArtifact.fileNameFor(targetArch);
    return File(
      p.join(
        cache.getArtifactDirectory(fileName).path,
        shorebirdEnv.shorebirdEngineRevision,
        fileName,
      ),
    );
  }

  File get _aotToolsFile {
    const executableName = 'aot-tools';
    final kernelFile = File(
      p.join(
        cache.getArtifactDirectory(executableName).path,
        shorebirdEnv.shorebirdEngineRevision,
        '$executableName.dill',
      ),
    );
    if (kernelFile.existsSync()) {
      return kernelFile;
    }

    // We shipped aot-tools as an executable in the past, so we return that if
    // no kernel file is found.
    return File(
      p.join(
        cache.getArtifactDirectory(executableName).path,
        shorebirdEnv.shorebirdEngineRevision,
        executableName,
      ),
    );
  }

  File get _iosEngineBinaryFile => _iosEngineBinary(
    p.join(
      shorebirdEnv.flutterDirectory.path,
      'bin',
      'cache',
      'artifacts',
      'engine',
      'ios-release',
    ),
  );

  File get _genSnapshotIosFile {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'ios-release',
        'gen_snapshot_arm64',
      ),
    );
  }

  File get _genSnapshotMacOsArm64File {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'darwin-x64-release',
        'gen_snapshot_arm64',
      ),
    );
  }

  File get _genSnapshotMacOsX64File {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'darwin-x64-release',
        'gen_snapshot_x64',
      ),
    );
  }

  File get _dartAotRuntimeFile {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'dart-sdk',
        'bin',
        'dartaotruntime',
      ),
    );
  }

  File get _dart2BytecodeSnapshotFile {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'dart-sdk',
        'bin',
        'snapshots',
        'dart2bytecode.dart.snapshot',
      ),
    );
  }

  File get _flutterProductPlatformDillFile {
    return File(
      p.join(
        shorebirdEnv.flutterDirectory.path,
        'bin',
        'cache',
        'artifacts',
        'engine',
        'common',
        'flutter_patched_sdk_product',
        'platform_strong.dill',
      ),
    );
  }
}

/// {@template shorebird_local_engine_artifacts}
/// A class that provides access to locally built Shorebird artifacts.
/// {@endtemplate}
class ShorebirdLocalEngineArtifacts implements ShorebirdArtifacts {
  /// {@macro shorebird_local_engine_artifacts}
  const ShorebirdLocalEngineArtifacts();

  @override
  String getArtifactPath({required ShorebirdArtifact artifact}) {
    switch (artifact) {
      case ShorebirdArtifact.analyzeSnapshotIos:
        return _analyzeSnapshotIosFile.path;
      case ShorebirdArtifact.analyzeSnapshotMacosArm64:
        return _analyzeSnapshotMacosFile('arm64').path;
      case ShorebirdArtifact.analyzeSnapshotMacosX64:
        return _analyzeSnapshotMacosFile('x64').path;
      case ShorebirdArtifact.aotTools:
        return _aotToolsFile.path;
      case ShorebirdArtifact.genSnapshotIos:
        return _genSnapshotIosFile.path;
      case ShorebirdArtifact.iosEngineBinary:
        return _iosEngineBinaryFile.path;
      case ShorebirdArtifact.macosEngineBinary:
        return _macosEngineBinary(
          p.join(
            engineConfig.localEngineSrcPath!,
            'out',
            engineConfig.localEngine,
          ),
        ).path;
      case ShorebirdArtifact.genSnapshotMacosFullReplacementArm64:
        return _localIosExecutable('gen_snapshot_arm64').path;
      case ShorebirdArtifact.genSnapshotMacosFullReplacementX64:
        return _localIosExecutable('gen_snapshot_x64').path;
      case ShorebirdArtifact.genSnapshotMacosArm64:
        return _genSnapshotMacosArm64File.path;
      case ShorebirdArtifact.genSnapshotMacosX64:
        return _genSnapshotMacosX64File.path;
      case ShorebirdArtifact.dartAotRuntime:
        return _dartAotRuntimeFile.path;
      case ShorebirdArtifact.dart2BytecodeSnapshot:
        return _dart2BytecodeSnapshotFile.path;
      case ShorebirdArtifact.flutterProductPlatformDill:
        return _flutterProductPlatformDillFile.path;
    }
  }

  File get _analyzeSnapshotIosFile {
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        engineConfig.localEngine,
        'clang_x64',
        'analyze_snapshot_arm64',
      ),
    );
  }

  File _analyzeSnapshotMacosFile(String targetArch) {
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        engineConfig.localEngine,
        'analyze_snapshot_$targetArch',
      ),
    );
  }

  File get _aotToolsFile {
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'flutter',
        'third_party',
        'dart',
        'pkg',
        'aot_tools',
        'bin',
        'aot_tools.dart',
      ),
    );
  }

  File get _iosEngineBinaryFile => _iosEngineBinary(
    p.join(
      engineConfig.localEngineSrcPath!,
      'out',
      engineConfig.localEngine,
    ),
  );

  File get _genSnapshotIosFile => _localIosExecutable('gen_snapshot_arm64');

  File _localIosExecutable(String name) {
    // Keep the candidate order identical to Flutter's LocalEngineArtifacts.
    const directories = [
      '.',
      'universal',
      'clang_x64',
      'clang_x86',
      'clang_i386',
      'clang_arm64',
      'clang_riscv64',
    ];
    for (final directory in directories) {
      final file = File(
        p.normalize(
          p.join(
            engineConfig.localEngineSrcPath!,
            'out',
            engineConfig.localEngine,
            directory,
            name,
          ),
        ),
      );
      final stat = file.statSync();
      if (stat.type == FileSystemEntityType.file && (stat.mode & 0x49) != 0) {
        return file;
      }
    }
    throw StateError(
      'Unable to find executable $name for the local iOS engine',
    );
  }

  File get _genSnapshotMacosArm64File {
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        engineConfig.localEngine,
        'artifacts_arm64',
        'gen_snapshot',
      ),
    );
  }

  File get _genSnapshotMacosX64File {
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        engineConfig.localEngine,
        'artifacts_x64',
        'gen_snapshot',
      ),
    );
  }

  File get _dartAotRuntimeFile {
    final localEngineHost = engineConfig.localEngineHost;
    if (localEngineHost == null) {
      throw StateError(
        'localEngineHost is required for local engine artifacts',
      );
    }
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        localEngineHost,
        'dartaotruntime',
      ),
    );
  }

  File get _dart2BytecodeSnapshotFile {
    final localEngineHost = engineConfig.localEngineHost;
    if (localEngineHost == null) {
      throw StateError(
        'localEngineHost is required for local engine artifacts',
      );
    }
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        localEngineHost,
        'dart-sdk',
        'bin',
        'snapshots',
        'dart2bytecode.dart.snapshot',
      ),
    );
  }

  File get _flutterProductPlatformDillFile {
    final localEngine = engineConfig.localEngine;
    if (localEngine == null) {
      throw StateError('localEngine is required for local engine artifacts');
    }
    return File(
      p.join(
        engineConfig.localEngineSrcPath!,
        'out',
        localEngine,
        'flutter_patched_sdk',
        'platform_strong.dill',
      ),
    );
  }
}

// Match Flutter's mandatory XCFramework and first macOS platform slice.
File _macosEngineBinary(String engineDirectory) {
  final xcframework = Directory(
    p.join(engineDirectory, 'FlutterMacOS.xcframework'),
  );
  if (xcframework.existsSync()) {
    for (final directory in xcframework.listSync().whereType<Directory>()) {
      if (p.basename(directory.path).startsWith('macos-')) {
        return File(
          p.join(directory.path, 'FlutterMacOS.framework', 'FlutterMacOS'),
        );
      }
    }
  }
  throw StateError(
    'Unable to find the selected macOS XCFramework platform slice',
  );
}

// Match Flutter's first physical-device xcframework slice selection.
File _iosEngineBinary(String engineDirectory) {
  final xcframework = Directory(p.join(engineDirectory, 'Flutter.xcframework'));
  if (xcframework.existsSync()) {
    for (final directory in xcframework.listSync().whereType<Directory>()) {
      final name = p.basename(directory.path);
      if (name.startsWith('ios-') && !name.endsWith('-simulator')) {
        return File(p.join(directory.path, 'Flutter.framework', 'Flutter'));
      }
    }
  }
  return File(
    p.join(
      xcframework.path,
      'ios-arm64',
      'Flutter.framework',
      'Flutter',
    ),
  );
}
