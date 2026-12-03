import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:mocktail/mocktail.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart' as open_patch;
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/archive_analysis/apple_archive_differ.dart';
import 'package:shorebird_cli/src/archive_analysis/release_selection_archive.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_bytecode_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_replacement_host.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/patch/ios_patcher.dart';
import 'package:shorebird_cli/src/commands/patch/macos_patcher.dart';
import 'package:shorebird_cli/src/commands/patch/patcher.dart';
import 'package:shorebird_cli/src/commands/release/releaser.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart' as cli_platform;
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/release_type.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';

class _MockHostResolver extends Mock implements IosReplacementHostResolver {}

/// Only platform hooks are replaced; release preparation and supplements
/// are real.
class _IosReleaser extends Releaser {
  _IosReleaser({required super.argResults, this.targetOS = 'ios'})
    : super(flavor: null, target: null);
  final String targetOS;

  @override
  ReleaseType get releaseType =>
      targetOS == 'macos' ? ReleaseType.macos : ReleaseType.ios;

  @override
  String get artifactDisplayName => 'iOS app';

  @override
  String get supplementPlatformSubdir => targetOS;

  @override
  String get supplementArtifactArch => 'ios_supplement';

  @override
  String get postReleaseInstructions => '';

  @override
  Future<void> assertArgsAreValid() async {}

  @override
  Future<void> assertPreconditions() async {}

  @override
  Future<FileSystemEntity> buildReleaseArtifacts() =>
      throw UnimplementedError();

  @override
  Future<String> getReleaseVersion({
    required FileSystemEntity releaseArtifactRoot,
  }) async => '1.2.3+4';

  @override
  Future<void> uploadReleaseArtifacts({
    required Release release,
    required String appId,
  }) async {}
}

void main() {
  useTempWorkingDirectory();
  for (final (targetOS, targetArch) in [
    ('ios', 'arm64'),
    ('macos', 'arm64'),
    ('macos', 'x64'),
  ]) {
    group('$targetOS/$targetArch', () => pipelineTests(targetOS, targetArch));
  }
}

void pipelineTests(String targetOS, String targetArch) {
  final wireArch = targetArch == 'x64' ? 'x86_64' : 'aarch64';
  final architecture = targetArch == 'x64' ? Arch.x86_64 : Arch.arm64;
  const appId = '11111111-1111-4111-8111-111111111111';
  const releaseVersion = '1.2.3+4';
  const releaseId = 42;
  const keyHex =
      '000102030405060708090a0b0c0d0e0f'
      '101112131415161718191a1b1c1d1e1f';
  const rootUri = 'package:example/main.dart';
  const originalUris = [rootUri, 'package:example/removed.dart'];
  const currentUris = ['package:example/added.dart', rootUri];

  late Directory project;
  late ArtifactBuilder builder;
  late ArtifactManager manager;
  late ShorebirdEnv env;
  late ShorebirdFlutter flutter;
  late ShorebirdLogger logger;
  late _MockHostResolver resolver;
  late IosReplacementHost host;
  late ArgResults args;
  late ShorebirdYaml yaml;
  late _IosReleaser releaser;
  late Patcher patcher;
  late Ditto ditto;
  late Map<String, String> buildEnvironment;
  late List<Invocation> compilations;
  late List<String> events;
  late List<Map<String, String>> nativeEnvironments;
  late open_patch.FullReplacementBundle baseline;
  late open_patch.FullReplacementBundle update;
  late File kernel;
  late File releaseArchive;
  Future<void> Function()? nativeBuild;

  ShorebirdYaml policy({
    bool full = true,
    bool structural = false,
    bool patch = false,
    int? protocol,
    String? payload,
  }) => ShorebirdYaml(
    appId: appId,
    selectionProtocol: protocol,
    aotPatchRuntimeMode: open_patch.runtimeModeDartBytecodeInterpreter,
    aotPatchFullReplacement: full,
    aotPatchStructuralUpdates: structural,
    aotPatchBytecodePath: payload,
    aotPatchAppBuildId: patch ? 'source-build-id' : releaseVersion,
    aotPatchSdkHash: 'released-sdk',
    aotPatchKeyId: 'released-key',
    aotPatchBaseFlavorId: 'free',
    aotPatchBaseLicenseType: 'free-license',
    aotPatchFlavorId: patch ? 'pro' : 'released-flavor',
    aotPatchLicenseType: patch ? 'pro-license' : 'released-license',
    aotPatchObfuscationMapHash: patch ? 'source-map' : 'released-map',
  );

  open_patch.FullReplacementBundle bundle({
    required List<int> component,
    open_patch.FullReplacementBundle? released,
    List<String> uris = originalUris,
    List<int>? hostAbi,
    String root = rootUri,
  }) {
    final digest = sha256.convert(component).bytes;
    final baseUris = released?.manifest.baselineUris ?? uris;
    return open_patch.FullReplacementBundle(
      component: component,
      manifest: open_patch.FullReplacementManifest(
        hostAbi:
            hostAbi ??
            [
              for (var i = 0; i < host.hostAbi.length; i += 2)
                int.parse(host.hostAbi.substring(i, i + 2), radix: 16),
            ],
        baselineDigest: released?.manifest.baselineDigest ?? digest,
        currentDigest: digest,
        rootUri: root,
        baselineUris: baseUris,
        currentUris: uris,
        removedUris: baseUris.where((uri) => !uris.contains(uri)).toList(),
      ),
    );
  }

  R scoped<R>(
    R Function() body, {
    ToolchainSecurity security = ToolchainSecurity.legacyToolchain,
  }) => runScoped(
    body,
    values: {
      artifactBuilderRef.overrideWith(() => builder),
      artifactManagerRef.overrideWith(() => manager),
      dittoRef.overrideWith(() => ditto),
      iosReplacementHostResolverRef.overrideWith(() => resolver),
      loggerRef.overrideWith(() => logger),
      shorebirdEnvRef.overrideWith(() => env),
      shorebirdFlutterRef.overrideWith(() => flutter),
      toolchainSecurityRef.overrideWith(() => security),
      cli_platform.platformRef.overrideWith(
        () => TestNativePlatform(
          environment: {
            'SHOREBIRD_AOT_PATCH_KEY_HEX': keyHex,
            'SHOREBIRD_AOT_PATCH_NONCE_HEX': '000102030405060708090a0b',
          },
        ),
      ),
    },
  );

  Directory getSupplement() => Directory(
    p.join(project.path, 'build', targetOS, 'shorebird'),
  );

  Map<String, Object?> readManifest() =>
      (jsonDecode(
                File(
                  p.join(
                    getSupplement().path,
                    IosBytecodeBuilder.manifestFileName,
                  ),
                ).readAsStringSync(),
              )
              as Map)
          .cast<String, Object?>();

  File writeCompiledRelease(
    Map<String, Object?> manifest, {
    List<int>? replacementBase,
    String name = 'release.zip',
    String? descriptorTarget,
    String? mappingDigest,
    Map<String, List<int>> extraFiles = const {},
  }) {
    final assets = targetOS == 'macos'
        ? 'Contents/Frameworks/App.framework/Resources/flutter_assets'
        : 'Runner.app/Frameworks/App.framework/flutter_assets';
    final compiledPolicy = utf8.encode(
      jsonEncode({
        'app_id': appId,
        if (manifest['selection_protocol'] == 2) 'selection_protocol': 2,
        'aot_patch_runtime_mode': open_patch.runtimeModeDartBytecodeInterpreter,
        'aot_patch_full_replacement': manifest['full_replacement'] ?? false,
        'aot_patch_structural_updates': manifest['structural_updates'],
        'aot_patch_replacement_base': 'shorebird_replacement_base.sbr',
        'aot_patch_host_abi': manifest['host_abi'],
        'aot_patch_sdk_hash': manifest['sdk_hash'],
        'aot_patch_base_snapshot_hash': manifest['base_snapshot_hash'],
        'aot_patch_base_flavor_id': manifest['base_flavor_id'],
        'aot_patch_base_license_type': manifest['base_license_type'],
        'aot_patch_key_id': manifest['key_id'],
        'aot_patch_app_build_id': releaseVersion,
        'patch_verification': 'strict',
        'patch_response_verification': 'required',
        'patch_public_key': 'compiled-public-key',
      }),
    );
    final descriptor = utf8.encode(
      jsonEncode({
        'schema': 1,
        'target': descriptorTarget ?? '${targetOS}_$targetArch',
        'carrier_present': mappingDigest != null,
        'mapping_sha256': ?mappingDigest,
      }),
    );
    final archive = Archive()
      ..addFile(
        ArchiveFile(
          '$assets/shorebird_native_assets.json',
          descriptor.length,
          descriptor,
        ),
      )
      ..addFile(
        ArchiveFile(
          '$assets/shorebird.yaml',
          compiledPolicy.length,
          compiledPolicy,
        ),
      );
    if (manifest['full_replacement'] == true) {
      final bytes = replacementBase ?? baseline.encode();
      archive.addFile(
        ArchiveFile(
          '$assets/shorebird_replacement_base.sbr',
          bytes.length,
          bytes,
        ),
      );
    }
    if (manifest['selection_protocol'] == 2) {
      final scope = utf8.encode(
        jsonEncode({
          'app_id': appId,
          'release_version': releaseVersion,
          'platform': targetOS,
          'arch': wireArch,
          'base_artifact_hash': manifest['base_snapshot_hash'],
          'host_abi_hash': manifest['host_abi'],
          'runtime_profile': 'interpreter-full',
        }),
      );
      archive.addFile(
        ArchiveFile(
          '$assets/shorebird_release_scope_${targetOS}_$wireArch.json',
          scope.length,
          scope,
        ),
      );
    }
    for (final entry in extraFiles.entries) {
      archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return File(p.join(project.path, name))
      ..writeAsBytesSync(ZipEncoder().encode(archive));
  }

  Future<void> release({bool full = true, bool structural = false}) async {
    yaml = policy(full: full, structural: structural);
    await scoped(() => releaser.runReleaseBuild((_, _) async {}));
    final manifest = readManifest()
      ..addAll({'release_id': releaseId, 'app_build_id': releaseVersion});
    File(
      p.join(getSupplement().path, IosBytecodeBuilder.manifestFileName),
    ).writeAsStringSync(jsonEncode(manifest));
    releaseArchive = writeCompiledRelease(manifest);
    patcher.releaseSupplementDirectory = getSupplement();
    yaml = policy(full: full, structural: structural, patch: true);
    compilations.clear();
    events.clear();
    clearInteractions(resolver);
  }

  Future<File> buildPatch() async {
    final archive = await scoped(
      () => patcher.buildPatchArtifact(releaseVersion: releaseVersion),
    );
    addTearDown(() => archive.parent.deleteSync(recursive: true));
    return archive;
  }

  Future<Map<Arch, PatchArtifactBundle>> packagePatch() => scoped(
    () => patcher.createPatchArtifacts(
      appId: appId,
      releaseId: releaseId,
      releaseVersion: releaseVersion,
      releaseArtifact: releaseArchive,
    ),
  );

  setUp(() {
    project = Directory.systemTemp.createTempSync('full-replacement-pipeline');
    addTearDown(() => project.deleteSync(recursive: true));
    builder = MockArtifactBuilder();
    manager = MockArtifactManager();
    env = MockShorebirdEnv();
    flutter = MockShorebirdFlutter();
    logger = MockShorebirdLogger();
    resolver = _MockHostResolver();
    host = IosReplacementHost(
      targetOS: targetOS,
      targetArch: targetArch,
      artifacts: {
        'engine': 'a' * 64,
        'gen_snapshot': 'b' * 64,
        'platform': 'c' * 64,
      },
      toolchainVersion: 'matching-product-toolchain',
      toolchainProvenance: {
        'dartaotruntime': 'd' * 64,
        'dart2bytecode': 'e' * 64,
      },
    );
    baseline = bundle(component: [0x33, 0x43, 0x42, 0x44, 1]);
    update = bundle(
      component: [0x33, 0x43, 0x42, 0x44, 2],
      released: baseline,
      uris: currentUris,
    );
    args = MockArgResults();
    when(() => args.options).thenReturn([]);
    when(() => args.rest).thenReturn([
      '--dart-define=APP=changed',
      if (targetOS == 'macos') '--target-platform=darwin-$targetArch',
    ]);
    when(() => args.wasParsed(any())).thenReturn(false);
    when(() => env.getShorebirdProjectRoot()).thenReturn(project);
    when(() => env.getShorebirdYaml()).thenAnswer((_) => yaml);
    when(
      () => env.buildDirectory,
    ).thenReturn(Directory(p.join(project.path, 'build')));
    when(
      () => env.flutterDirectory,
    ).thenReturn(Directory(p.join(project.path, 'flutter')));
    when(() => env.iosPodfileLockHash).thenReturn(null);
    when(() => flutter.refreshVersionMetadata()).thenAnswer((_) async {});
    when(() => flutter.getConfig()).thenReturn({});
    when(() => resolver.resolve()).thenAnswer((_) async => host);
    when(
      () => resolver.resolve(targetOS: 'macos', targetArch: targetArch),
    ).thenAnswer((_) async => host);
    when(() => logger.progress(any())).thenReturn(MockProgress());
    buildEnvironment = {'PRESERVED': 'original'};
    when(
      () => builder.iosInterpreterBuildEnvironment,
    ).thenAnswer((_) => buildEnvironment);
    when(() => builder.iosInterpreterBuildEnvironment = any()).thenAnswer((
      invocation,
    ) {
      return buildEnvironment =
          invocation.positionalArguments.single as Map<String, String>;
    });
    File(p.join(project.path, 'lib', 'main.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync('void main() {}');
    kernel = File(p.join(project.path, 'native', 'app.dill'))
      ..createSync(recursive: true)
      ..writeAsStringSync('mock kernel');
    final xcarchive = Directory(
      p.join(project.path, 'native', 'Runner.xcarchive'),
    )..createSync(recursive: true);
    File(
      p.join(xcarchive.path, 'Info.plist'),
    ).writeAsStringSync('native archive');
    when(() => manager.getXcarchiveDirectory()).thenReturn(xcarchive);
    ditto = MockDitto();
    final app = Directory(p.join(project.path, 'native', 'Runner.app'))
      ..createSync(recursive: true);
    when(
      () => manager.getMacOSAppDirectory(flavor: any(named: 'flavor')),
    ).thenReturn(app);
    when(
      () => ditto.archive(
        source: any(named: 'source'),
        destination: any(named: 'destination'),
      ),
    ).thenAnswer((_) async {});
    when(() => env.macosPodfileLockHash).thenReturn(null);
    compilations = [];
    events = [];
    nativeEnvironments = [];
    nativeBuild = null;
    when(
      () => builder.buildDartBytecodeSnapshot(
        inputFilePath: any(named: 'inputFilePath'),
        outFilePath: any(named: 'outFilePath'),
        packageConfigPath: any(named: 'packageConfigPath'),
        dartDefines: any(named: 'dartDefines'),
        experiments: any(named: 'experiments'),
        patchBasePath: any(named: 'patchBasePath'),
        structuralUpdates: any(named: 'structuralUpdates'),
        fullReplacement: any(named: 'fullReplacement'),
        hostAbi: any(named: 'hostAbi'),
        targetOS: any(named: 'targetOS'),
        targetArch: any(named: 'targetArch'),
      ),
    ).thenAnswer((invocation) async {
      compilations.add(invocation);
      final patch = invocation.namedArguments[#patchBasePath] != null;
      events.add(patch ? 'compile patch' : 'compile baseline');
      final full = invocation.namedArguments[#fullReplacement] == true;
      return File(invocation.namedArguments[#outFilePath] as String)
        ..createSync(recursive: true)
        ..writeAsBytesSync(
          full
              ? (patch ? update : baseline).encode()
              : utf8.encode(patch ? 'legacy update' : 'legacy baseline'),
        );
    });
    when(
      () => builder.buildIpa(
        codesign: any(named: 'codesign'),
        flavor: any(named: 'flavor'),
        target: any(named: 'target'),
        args: any(named: 'args'),
        base64PublicKey: any(named: 'base64PublicKey'),
      ),
    ).thenAnswer((_) async {
      events.add('native');
      nativeEnvironments.add(Map.of(buildEnvironment));
      await nativeBuild?.call();
      return AppleBuildResult(kernelFile: kernel);
    });
    when(
      () => builder.buildMacos(
        codesign: any(named: 'codesign'),
        flavor: any(named: 'flavor'),
        target: any(named: 'target'),
        args: any(named: 'args'),
        base64PublicKey: any(named: 'base64PublicKey'),
      ),
    ).thenAnswer((_) async {
      events.add('native');
      nativeEnvironments.add(Map.of(buildEnvironment));
      await nativeBuild?.call();
      return AppleBuildResult(kernelFile: kernel);
    });
    when(
      () => manager.createDiff(
        releaseArtifactPath: any(named: 'releaseArtifactPath'),
        patchArtifactPath: any(named: 'patchArtifactPath'),
      ),
    ).thenAnswer((invocation) async {
      expect(
        File(
          invocation.namedArguments[#releaseArtifactPath] as String,
        ).readAsBytesSync(),
        isEmpty,
      );
      events.add('transport');
      return (File(
        p.join(project.path, 'transport.patch'),
      )..writeAsBytesSync([1, 2, 3])).path;
    });
    yaml = policy();
    releaser = _IosReleaser(argResults: args, targetOS: targetOS);
    patcher = targetOS == 'macos'
        ? MacosPatcher(
            argParser: ArgParser(),
            argResults: args,
            flavor: null,
            target: null,
          )
        : IosPatcher(
            argParser: ArgParser(),
            argResults: args,
            flavor: null,
            target: null,
          );
  });

  test(
    'release binds the native host and supplement '
    'to the exact compiled wrapper',
    () async {
      final previous = buildEnvironment;
      final result = await scoped(
        () => releaser.runReleaseBuild((buildArgs, key) async {
          expect(buildArgs, [
            '--dart-define=APP=changed',
            if (targetOS == 'macos') '--target-platform=darwin-$targetArch',
          ]);
          expect(buildEnvironment['SHOREBIRD_AOT_HOST_ABI'], host.hostAbi);
          final nativeBase = File(
            buildEnvironment['SHOREBIRD_AOT_REPLACEMENT_BASE']!,
          );
          expect(nativeBase.readAsBytesSync(), baseline.encode());
          expect(
            buildEnvironment['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
            open_patch.sha256Hex(baseline.encode()),
          );
          expect(buildEnvironment['PRESERVED'], 'original');
          return 'native release';
        }),
      );
      expect(compilations.single.namedArguments[#targetOS], targetOS);
      expect(compilations.single.namedArguments[#targetArch], targetArch);
      expect(result, 'native release');
      expect(buildEnvironment, same(previous));
      if (targetOS == 'macos') {
        verify(
          () => resolver.resolve(targetOS: 'macos', targetArch: targetArch),
        ).called(1);
      } else {
        verify(() => resolver.resolve()).called(1);
      }
      expect(compilations, hasLength(1));
      final compile = compilations.single.namedArguments;
      expect(compile[#fullReplacement], isTrue);
      expect(compile[#structuralUpdates], isFalse);
      expect(compile[#hostAbi], host.hostAbi);
      expect(compile[#patchBasePath], isNull);
      final manifest = readManifest();
      expect(manifest['full_replacement'], isTrue);
      for (final field in host.manifest.entries) {
        expect(manifest[field.key], field.value, reason: field.key);
      }
      expect(
        manifest['base_snapshot_hash'],
        open_patch.sha256Hex(baseline.encode()),
      );
      expect(
        File(
          p.join(getSupplement().path, IosBytecodeBuilder.baselineFileName),
        ).readAsBytesSync(),
        baseline.encode(),
      );
    },
  );

  test(
    'release native failure restores environment and creates no supplement',
    () async {
      final previous = buildEnvironment;
      final failure = StateError('native release failed');
      await expectLater(
        scoped(
          () => releaser.runReleaseBuild<void>((_, _) async => throw failure),
        ),
        throwsA(same(failure)),
      );
      expect(buildEnvironment, same(previous));
      expect(getSupplement().existsSync(), isFalse);
    },
  );

  if (targetOS == 'macos') {
    test(
      'release rejects compiler output that is an update instead of B',
      () async {
        baseline = update;
        await expectLater(
          scoped(() => releaser.runReleaseBuild((_, _) async {})),
          throwsA(isA<ArtifactBuildException>()),
        );
        expect(nativeEnvironments, isEmpty);
        expect(getSupplement().existsSync(), isFalse);
      },
    );
  }

  if (targetOS == 'macos' && targetArch == 'arm64') {
    test(
      'managed macOS rejects a wrong mode before baseline compilation',
      () async {
        when(() => args.rest).thenReturn([
          '--target-platform=darwin-arm64',
          '--profile',
        ]);
        final security = ToolchainSecurity(
          profile: SecurityProfile.hardened,
          toolchainId: 'sha256:${'a' * 64}',
          developmentExceptions: false,
        );
        await expectLater(
          scoped(
            () => releaser.runReleaseBuild<void>((_, _) async {}),
            security: security,
          ),
          throwsA(isA<ArtifactBuildException>()),
        );
        expect(compilations, isEmpty);
        expect(nativeEnvironments, isEmpty);
        verifyZeroInteractions(resolver);
      },
    );
  }

  test(
    'protocol 2 compares the current domain with a bound temporary scope '
    'and publishes the original-bound update',
    () async {
      yaml = policy(protocol: 2);
      await scoped(
        () => releaser.runReleaseBuild((_, _) async {
          final scope =
              jsonDecode(buildEnvironment['SHOREBIRD_RELEASE_SCOPE']!) as Map;
          expect(scope.keys, hasLength(7));
          expect(scope['release_version'], releaseVersion);
          expect(scope['arch'], wireArch);
          expect(
            scope['base_artifact_hash'],
            open_patch.sha256Hex(baseline.encode()),
          );
          expect(scope['host_abi_hash'], host.hostAbi);
          expect(
            File(
              buildEnvironment['SHOREBIRD_INTERPRETER_BASE']!,
            ).readAsBytesSync(),
            baseline.encode(),
          );
        }),
      );
      final manifest = readManifest()
        ..addAll({'release_id': releaseId, 'app_build_id': releaseVersion});
      File(
        p.join(getSupplement().path, IosBytecodeBuilder.manifestFileName),
      ).writeAsStringSync(jsonEncode(manifest));
      releaseArchive = writeCompiledRelease(manifest);
      patcher
        ..releaseSupplementDirectory = getSupplement()
        ..selectionProtocol = 2;
      yaml = ShorebirdYaml.fromJson({
        ...policy(patch: true, protocol: 2).toJson(),
        'aot_patch_key_id': 'pro-specific-key',
      });
      when(() => args.options).thenReturn(['variant']);
      when(() => args['variant']).thenReturn('pro');
      compilations.clear();
      events.clear();
      final originalArchive = releaseArchive.readAsBytesSync();
      final originalManifest = readManifest();
      final originalScope = ReleaseSelectionArchive.verifyPackage(
        releaseArchive,
        appId: appId,
        version: releaseVersion,
        platform: targetOS,
        expectedPublicKey: 'compiled-public-key',
        arch: wireArch,
      );
      nativeBuild = () async {
        // The native compiler requires the current domain, not the release's
        // removed libraries. Check this at the native boundary before
        // packaging.
        final comparison = open_patch.FullReplacementBundle.decode(
          File(
            buildEnvironment['SHOREBIRD_AOT_REPLACEMENT_BASE']!,
          ).readAsBytesSync(),
        );
        expect(events, ['compile patch', 'native']);
        expect(comparison.manifest.isBaseline, isTrue);
        expect(comparison.manifest.baselineUris, currentUris);
        expect(comparison.component, update.component);
      };
      await buildPatch();
      final native = nativeEnvironments.single;
      final comparisonBytes = File(
        native['SHOREBIRD_AOT_REPLACEMENT_BASE']!,
      ).readAsBytesSync();
      expect(
        File(native['SHOREBIRD_INTERPRETER_BASE']!).readAsBytesSync(),
        comparisonBytes,
      );
      expect(
        native['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
        open_patch.sha256Hex(comparisonBytes),
      );
      final scope = jsonDecode(native['SHOREBIRD_RELEASE_SCOPE']!) as Map;
      expect(
        scope['base_artifact_hash'],
        open_patch.sha256Hex(comparisonBytes),
      );
      expect(scope, {
        ...originalScope.toJson(),
        'base_artifact_hash': open_patch.sha256Hex(comparisonBytes),
      });
      final comparisonArchive = writeCompiledRelease(
        {
          ...manifest,
          'base_snapshot_hash': native['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
        },
        replacementBase: comparisonBytes,
        name: 'comparison.zip',
      );
      expect(
        ReleaseSelectionArchive.verifyPackage(
          comparisonArchive,
          appId: appId,
          version: releaseVersion,
          platform: targetOS,
          expectedPublicKey: 'compiled-public-key',
          arch: wireArch,
        ).toJson(),
        scope,
      );
      expect(
        await scoped(
          () => patcher.archiveDifferOverride!.changedFiles(
            releaseArchive.path,
            comparisonArchive.path,
          ),
        ),
        isEmpty,
      );
      final artifacts = await packagePatch();
      final artifact = artifacts.values.single;
      expect(artifact.artifactKeyId, 'pro-specific-key');
      expect(artifact.variantId, 'pro');
      final encrypted = open_patch.EncryptedPatchArtifact.fromJson(
        (jsonDecode(
                  File(
                    p.join(
                      project.path,
                      'build',
                      '${targetOS}_interpreter_patch.vmcode',
                    ),
                  ).readAsStringSync(),
                )
                as Map)
            .cast<String, Object?>(),
      );
      final published = encrypted
          .decrypt(open_patch.readKey(keyHex))
          .reconstruct(const []);
      expect(published, update.encode());
      open_patch.FullReplacementBundle.decode(
        published,
      ).validateUpdateAgainst(baseline);
      expect(
        encrypted.metadata.baseSnapshotHash,
        originalScope.baseArtifactHash,
      );
      expect(readManifest(), originalManifest);
      expect(releaseArchive.readAsBytesSync(), originalArchive);
      expect(compilations, hasLength(1));
      expect(buildEnvironment, {'PRESERVED': 'original'});
    },
  );

  test(
    'full patch compiles once before native comparison '
    'and publishes the original-bound update',
    () async {
      await release();
      final previous = buildEnvironment;
      await buildPatch();
      expect(events, ['compile patch', 'native']);
      expect(compilations, hasLength(1));
      final compile = compilations.single.namedArguments;
      expect(compile[#fullReplacement], isTrue);
      expect(compile[#structuralUpdates], isFalse);
      expect(compile[#hostAbi], host.hostAbi);
      expect(
        compile[#patchBasePath],
        p.join(getSupplement().path, IosBytecodeBuilder.baselineFileName),
      );
      if (targetOS == 'macos') {
        verify(
          () => resolver.resolve(targetOS: 'macos', targetArch: targetArch),
        ).called(1);
      } else {
        verify(() => resolver.resolve()).called(1);
      }
      final native = nativeEnvironments.single;
      final comparisonBytes = File(
        native['SHOREBIRD_AOT_REPLACEMENT_BASE']!,
      ).readAsBytesSync();
      final comparison = open_patch.FullReplacementBundle.decode(
        comparisonBytes,
      );
      expect(comparison.component, update.component);
      expect(comparison.manifest.isBaseline, isTrue);
      expect(comparison.manifest.baselineUris, currentUris);
      expect(comparison.manifest.currentUris, currentUris);
      expect(comparison.manifest.removedUris, isEmpty);
      expect(comparison.manifest.baselineDigest, update.manifest.currentDigest);
      expect(
        native['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
        open_patch.sha256Hex(comparisonBytes),
      );
      expect(
        native['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
        isNot(open_patch.sha256Hex(baseline.encode())),
      );
      expect(native['SHOREBIRD_AOT_HOST_ABI'], host.hostAbi);
      final manifest = readManifest();
      for (final entry in {
        'APP_BUILD_ID': 'compiled_app_build_id',
        'BASE_FLAVOR_ID': 'base_flavor_id',
        'BASE_LICENSE_TYPE': 'base_license_type',
        'SDK_HASH': 'sdk_hash',
        'KEY_ID': 'key_id',
        'FLAVOR_ID': 'flavor_id',
        'LICENSE_TYPE': 'license_type',
        'OBFUSCATION_MAP_HASH': 'obfuscation_map_hash',
      }.entries) {
        expect(
          native['SHOREBIRD_AOT_PATCH_${entry.key}'],
          manifest[entry.value],
          reason: entry.key,
        );
      }
      expect(native['PRESERVED'], 'original');
      expect(buildEnvironment, same(previous));
      expect(patcher.archiveDifferOverride, isNotNull);
      final nativeComparisonArchive = writeCompiledRelease(
        {
          ...manifest,
          'base_snapshot_hash': native['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
        },
        replacementBase: comparisonBytes,
        name: 'comparison.zip',
      );
      final archiveDiff = await scoped(
        () => patcher.archiveDifferOverride!.changedFiles(
          releaseArchive.path,
          nativeComparisonArchive.path,
        ),
      );
      expect(archiveDiff, isEmpty);

      final artifacts = await packagePatch();
      expect(events, ['compile patch', 'native', 'transport']);
      final envelope = File(
        p.join(project.path, 'build', '${targetOS}_interpreter_patch.vmcode'),
      );
      final encrypted = open_patch.EncryptedPatchArtifact.fromJson(
        (jsonDecode(envelope.readAsStringSync()) as Map)
            .cast<String, Object?>(),
      );
      final publishedBytes = encrypted
          .decrypt(open_patch.readKey(keyHex))
          .reconstruct(const []);
      expect(publishedBytes, update.encode());
      final published = open_patch.FullReplacementBundle.decode(publishedBytes)
        ..validateUpdateAgainst(baseline);
      expect(published.manifest.baselineUris, originalUris);
      expect(published.manifest.currentUris, currentUris);
      expect(published.manifest.removedUris, ['package:example/removed.dart']);
      expect(published.manifest.isBaseline, isFalse);
      expect(
        encrypted.metadata.baseSnapshotHash,
        open_patch.sha256Hex(baseline.encode()),
      );
      expect(encrypted.metadata.targetOs, targetOS);
      expect(artifacts.keys, [architecture]);
      expect(encrypted.metadata.targetArch, targetArch);
      expect(encrypted.metadata.flavorId, 'pro');
      expect(
        artifacts[architecture]!.hash,
        open_patch.sha256Hex(envelope.readAsBytesSync()),
      );
      expect(compilations, hasLength(1));
    },
  );

  test(
    'native patch failure restores policy and stops before transport creation',
    () async {
      await release();
      final previous = buildEnvironment;
      final failure = StateError('native check failed');
      nativeBuild = () async => throw failure;
      await expectLater(
        () async {
          await buildPatch();
          await packagePatch();
        },
        throwsA(same(failure)),
      );
      expect(events, ['compile patch', 'native']);
      expect(buildEnvironment, same(previous));
      expect(
        File(
          p.join(project.path, 'build', '${targetOS}_interpreter_patch.vmcode'),
        ).existsSync(),
        isFalse,
      );
      verifyNever(
        () => manager.createDiff(
          releaseArtifactPath: any(named: 'releaseArtifactPath'),
          patchArtifactPath: any(named: 'patchArtifactPath'),
        ),
      );
    },
  );

  test(
    'comparison keeps plugin/assets/mapping changes and rejects cross-target provenance',
    () async {
      await release();
      await buildPatch();
      final native = nativeEnvironments.single;
      final currentBase = File(
        native['SHOREBIRD_AOT_REPLACEMENT_BASE']!,
      ).readAsBytesSync();
      final manifest = {
        ...readManifest(),
        'base_snapshot_hash': native['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
      };
      final wrongTarget = writeCompiledRelease(
        manifest,
        replacementBase: currentBase,
        name: 'wrong-target.zip',
        descriptorTarget: targetOS == 'macos' ? 'ios_arm64' : 'macos_arm64',
      );
      await expectLater(
        patcher.archiveDifferOverride!.changedFiles(
          releaseArchive.path,
          wrongTarget.path,
        ),
        throwsA(isA<FormatException>()),
      );
      final assetRoot = targetOS == 'macos'
          ? 'Contents/Frameworks/App.framework/Resources/flutter_assets'
          : 'Runner.app/Frameworks/App.framework/flutter_assets';
      const plugin = 'Contents/Frameworks/plugin.dylib';
      final asset = '$assetRoot/config.json';
      final comparison = writeCompiledRelease(
        manifest,
        replacementBase: currentBase,
        name: 'changed.zip',
        mappingDigest: 'f' * 64,
        extraFiles: {
          plugin: [1, 2, 3],
          asset: utf8.encode('changed asset'),
        },
      );
      final diff =
          await scoped(
                () => patcher.archiveDifferOverride!.changedFiles(
                  releaseArchive.path,
                  comparison.path,
                ),
              )
              as AppleFileSetDiff;
      expect(diff.addedPaths, containsAll([plugin, asset]));
      expect(
        diff.nativePaths,
        containsAll([plugin, '$assetRoot/shorebird_native_assets.json']),
      );
      expect(diff.nativePaths, isNot(contains(asset)));
    },
  );

  if (targetOS == 'macos') {
    test(
      'original full scope and supplement reject the other macOS architecture',
      () async {
        yaml = policy(protocol: 2);
        await scoped(() => releaser.runReleaseBuild((_, _) async {}));
        final manifest = readManifest()
          ..addAll({'release_id': releaseId, 'app_build_id': releaseVersion});
        File(
          p.join(getSupplement().path, IosBytecodeBuilder.manifestFileName),
        ).writeAsStringSync(jsonEncode(manifest));
        final package = writeCompiledRelease(manifest);
        expect(
          () => ReleaseSelectionArchive.verifyPackage(
            package,
            appId: appId,
            version: releaseVersion,
            platform: 'macos',
            arch: wireArch == 'x86_64' ? 'aarch64' : 'x86_64',
            expectedPublicKey: 'compiled-public-key',
          ),
          throwsFormatException,
        );
        final released = ReleaseSelectionArchive.verifyPackage(
          package,
          appId: appId,
          version: releaseVersion,
          platform: 'macos',
          arch: wireArch,
          expectedPublicKey: 'compiled-public-key',
        );
        expect(released.hostAbiHash, host.hostAbi);
        patcher.releaseSupplementDirectory = getSupplement();
        events.clear();
        manifest['target_arch'] = targetArch == 'x64' ? 'arm64' : 'x64';
        File(
          p.join(getSupplement().path, IosBytecodeBuilder.manifestFileName),
        ).writeAsStringSync(jsonEncode(manifest));
        await expectLater(buildPatch(), throwsA(isA<ArtifactBuildException>()));
        expect(events, isEmpty);
      },
    );
  }

  test(
    'a different native host is rejected before compiler or native build',
    () async {
      await release();
      when(
        () => resolver.resolve(targetOS: targetOS, targetArch: targetArch),
      ).thenAnswer(
        (_) async => IosReplacementHost(
          targetOS: targetOS,
          targetArch: targetArch,
          artifacts: {...host.artifacts, 'engine': 'f' * 64},
          toolchainVersion: host.toolchainVersion,
          toolchainProvenance: host.toolchainProvenance,
        ),
      );
      await expectLater(buildPatch(), throwsA(isA<ArtifactBuildException>()));
      expect(events, isEmpty);
      expect(buildEnvironment, {'PRESERVED': 'original'});
    },
  );

  test(
    'a valid configured replacement uses the same comparison and publication '
    'without recompiling',
    () async {
      await release();
      File(
        p.join(project.path, 'external.sbr'),
      ).writeAsBytesSync(update.encode());
      yaml = policy(patch: true, payload: 'external.sbr');
      await buildPatch();
      expect(events, ['native']);
      expect(compilations, isEmpty);
      final comparison = open_patch.FullReplacementBundle.decode(
        File(
          nativeEnvironments.single['SHOREBIRD_AOT_REPLACEMENT_BASE']!,
        ).readAsBytesSync(),
      );
      expect(comparison.manifest.isBaseline, isTrue);
      expect(comparison.manifest.baselineUris, currentUris);
      expect(comparison.component, update.component);
      await packagePatch();
      final envelope = open_patch.EncryptedPatchArtifact.fromJson(
        (jsonDecode(
                  File(
                    p.join(
                      project.path,
                      'build',
                      '${targetOS}_interpreter_patch.vmcode',
                    ),
                  ).readAsStringSync(),
                )
                as Map)
            .cast<String, Object?>(),
      );
      expect(
        envelope.decrypt(open_patch.readKey(keyHex)).reconstruct(const []),
        update.encode(),
      );
      expect(compilations, isEmpty);
    },
  );

  for (final mismatch in ['host', 'baseline', 'domain']) {
    test(
      'configured replacement rejects a mismatched $mismatch '
      'before native build or publication',
      () async {
        await release();
        final otherBaseline = bundle(
          component: [
            0x33,
            0x43,
            0x42,
            0x44,
            if (mismatch == 'baseline') 9 else 1,
          ],
          uris: mismatch == 'domain' ? [rootUri] : originalUris,
        );
        final payload = bundle(
          component: update.component,
          released: otherBaseline,
          uris: currentUris,
          hostAbi: mismatch == 'host' ? List.filled(32, 0xff) : null,
        );
        File(
          p.join(project.path, 'external.sbr'),
        ).writeAsBytesSync(payload.encode());
        yaml = policy(patch: true, payload: 'external.sbr');
        await expectLater(buildPatch(), throwsA(isA<FormatException>()));
        await expectLater(packagePatch(), throwsA(isA<FormatException>()));
        expect(events, isEmpty);
        expect(buildEnvironment, {'PRESERVED': 'original'});
      },
    );
  }

  test('source profile cannot downgrade a full replacement release', () async {
    await release();
    yaml = policy(full: false, patch: true, payload: 'external.sbr');
    await expectLater(buildPatch(), throwsA(isA<ArtifactBuildException>()));
    await expectLater(packagePatch(), throwsA(isA<ArtifactBuildException>()));
    expect(events, isEmpty);
    verifyZeroInteractions(resolver);
  });

  for (final structural in [false, true]) {
    if (targetOS == 'macos') {
      test('rejects body/additive macOS structural=$structural', () async {
        await expectLater(
          release(full: false, structural: structural),
          throwsA(isA<ArtifactBuildException>()),
        );
        expect(events, isEmpty);
      });
      continue;
    }
    test(
      'legacy structural=$structural keeps '
      'the original native-then-bytecode flow',
      () async {
        await release(full: false, structural: structural);
        final previous = buildEnvironment;
        await buildPatch();
        expect(events, ['native', 'compile patch']);
        expect(compilations, hasLength(1));
        final compile = compilations.single.namedArguments;
        expect(compile[#fullReplacement], isFalse);
        expect(compile[#structuralUpdates], structural);
        expect(compile[#hostAbi], isNull);
        expect(
          compile[#patchBasePath],
          p.join(getSupplement().path, IosBytecodeBuilder.baselineFileName),
        );
        expect(
          nativeEnvironments.single.containsKey(
            'SHOREBIRD_AOT_REPLACEMENT_BASE',
          ),
          isFalse,
        );
        expect(
          nativeEnvironments.single['SHOREBIRD_AOT_BASE_SNAPSHOT_HASH'],
          open_patch.sha256Hex(utf8.encode('legacy baseline')),
        );
        expect(buildEnvironment, same(previous));
        expect(patcher.archiveDifferOverride, isNull);
        verifyZeroInteractions(resolver);
        final artifacts = await packagePatch();
        expect(artifacts.keys, [architecture]);
      },
    );
  }
}
