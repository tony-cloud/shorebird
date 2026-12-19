import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_replacement_host.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_apple_boot_mount.dart';
import 'package:shorebird_cli/src/shorebird_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';

class _Arm64Host extends LocalAbi {
  @override
  Abi get current => Abi.macosArm64;
}

void main() {
  useTempWorkingDirectory();

  group(IosReplacementHost, () {
    IosReplacementHost host({
      String version = 'version',
      String runtime = 'x',
    }) => IosReplacementHost(
      artifacts: {
        'engine': 'a' * 64,
        'gen_snapshot': 'b' * 64,
        'platform': 'c' * 64,
      },
      toolchainVersion: version,
      toolchainProvenance: {'dartaotruntime': runtime},
    );

    test('matches the independent u32 little endian SHA-256 fixture', () {
      expect(
        host().hostAbi,
        '26f4a45b3cdd50b49c8e5cc102d7ecd99e87777e6454d51662c9c793567bbcef',
      );
    });

    test(
      'macOS has an independent desktop ARM64 domain and release binding',
      () {
        final mac = IosReplacementHost(
          targetOS: 'macos',
          artifacts: host().artifacts,
          toolchainVersion: 'version',
          toolchainProvenance: {},
        );
        expect(
          mac.hostAbi,
          'c8ad62729c6baf7b76f9ae6ae0591ee2ba9b1fca858c9b84a14630d9210eaaaa',
        );
        expect(mac.hostAbi, isNot(host().hostAbi));
        mac.validateReleased(mac.manifest);
        for (final manifest in [
          host().manifest,
          {...mac.manifest, 'target_os': 'ios'},
          {...mac.manifest, 'target_arch': 'x64'},
        ]) {
          expect(
            () => mac.validateReleased(manifest),
            throwsA(isA<ArtifactBuildException>()),
          );
        }
      },
    );

    test(
      'macOS x64 binds a distinct architecture stamp '
      'and rejects ARM64 manifests',
      () {
        final arm = IosReplacementHost(
          targetOS: 'macos',
          artifacts: host().artifacts,
          toolchainVersion: 'version',
          toolchainProvenance: {},
        );
        final intel = IosReplacementHost(
          targetOS: 'macos',
          targetArch: 'x64',
          artifacts: host().artifacts,
          toolchainVersion: 'version',
          toolchainProvenance: {},
        );
        expect(
          intel.hostAbi,
          '8d0aabf6906605e60bc9b44c36b3fdb9176eb245518c1778cd6b891fc040aee5',
        );
        expect(intel.hostAbi, isNot(arm.hostAbi));
        expect(intel.manifest['target_arch'], 'x64');
        intel.validateReleased(intel.manifest);
        expect(
          () => intel.validateReleased(arm.manifest),
          throwsA(isA<ArtifactBuildException>()),
        );
        expect(
          () => IosReplacementHost(
            targetArch: 'x64',
            artifacts: host().artifacts,
            toolchainVersion: 'version',
            toolchainProvenance: {},
          ),
          throwsA(isA<ArtifactBuildException>()),
        );
      },
    );

    test(
      'macOS architecture selection is explicit and never shrinks universal',
      () {
        validateMacosFullReplacementBuildArgs([
          '--target-platform=darwin-arm64',
        ]);
        validateMacosFullReplacementBuildArgs([
          '--target-platform',
          'darwin-arm64',
        ]);
        expect(
          validateMacosFullReplacementBuildArgs([
            '--target-platform=darwin-x64',
          ]),
          'x64',
        );
        for (final args in [
          <String>[],
          ['--target-platform=darwin-x64,darwin-arm64'],
          ['--target-platform=darwin-arm64', '--target-platform=darwin-arm64'],
          ['--target-platform=darwin-arm64', '--obfuscate'],
        ]) {
          expect(
            () => validateMacosFullReplacementBuildArgs(args),
            throwsA(isA<ArtifactBuildException>()),
          );
        }
      },
    );

    test('host runtime architecture does not change the ABI binding', () {
      final release = host(runtime: 'macos_arm64');
      final patch = host(runtime: 'macos_x64');
      expect(release.hostAbi, patch.hostAbi);
      patch.validateReleased(release.manifest);
    });

    test('managed macOS requires PRODUCT before compiling a baseline', () {
      const arm64 = '--target-platform=darwin-arm64';
      expect(
        validateMacosFullReplacementBuildArgs(
          [arm64, '--release', '--extra-front-end-options=--verbosity=error'],
          managed: true,
        ),
        'arm64',
      );
      for (final flag in [
        '--debug',
        '--profile',
        '--jit-release',
        '--no-release',
        '--no-profile',
        '--release=false',
        '--local-engine=other',
      ]) {
        expect(
          () => validateMacosFullReplacementBuildArgs([
            arm64,
            flag,
          ], managed: true),
          throwsA(isA<ArtifactBuildException>()),
          reason: flag,
        );
      }
      expect(
        () => validateMacosFullReplacementBuildArgs([
          '--target-platform=darwin-x64',
        ], managed: true),
        throwsA(isA<ArtifactBuildException>()),
      );
    });

    test('validates the immutable release native artifacts and version', () {
      final current = host();
      current.validateReleased(current.manifest);
      for (final altered in [
        <String, Object?>{},
        {...current.manifest, 'host_abi_schema': 2},
        {...current.manifest, 'host_abi': 'd' * 64},
        {...current.manifest, 'host_artifacts': <String, String>{}},
        {
          ...current.manifest,
          'host_artifacts': {...current.artifacts, 'engine': 'd' * 64},
        },
        {...current.manifest, 'host_toolchain_version': 'other'},
      ]) {
        expect(
          () => current.validateReleased(altered),
          throwsA(isA<ArtifactBuildException>()),
        );
      }
    });
  });

  group(IosReplacementHostResolver, () {
    late ShorebirdArtifacts artifacts;
    late ShorebirdProcess process;
    late Map<ShorebirdArtifact, File> files;
    const resolver = IosReplacementHostResolver();
    const version = 'Dart SDK version: 3.14.0-edge.revision (main) (timestamp)';

    Future<IosReplacementHost> resolve({
      EngineConfig? engineConfig,
      String targetOS = 'ios',
      String targetArch = 'arm64',
    }) => runScoped(
      () => resolver.resolve(targetOS: targetOS, targetArch: targetArch),
      values: {
        shorebirdArtifactsRef.overrideWith(() => artifacts),
        processRef.overrideWith(() => process),
        engineConfigRef.overrideWith(
          () => engineConfig ?? const EngineConfig.empty(),
        ),
        toolchainSecurityRef.overrideWith(
          () => ToolchainSecurity.legacyToolchain,
        ),
      },
    );

    void setVersion(ShorebirdArtifact artifact, String output) {
      when(
        () => process.run(
          files[artifact]!.path,
          ['--version'],
          useVendedFlutter: false,
        ),
      ).thenAnswer(
        (_) async => ShorebirdProcessResult(
          exitCode: 0,
          stdout: '',
          stderr: output,
        ),
      );
    }

    setUp(() {
      final engine = Directory('engine');
      if (engine.existsSync()) engine.deleteSync(recursive: true);
      artifacts = MockShorebirdArtifacts();
      process = MockShorebirdProcess();
      files = {
        for (final artifact in [
          ShorebirdArtifact.iosEngineBinary,
          ShorebirdArtifact.macosEngineBinary,
          ShorebirdArtifact.genSnapshotMacosFullReplacementArm64,
          ShorebirdArtifact.genSnapshotMacosFullReplacementX64,
          ShorebirdArtifact.genSnapshotIos,
          ShorebirdArtifact.flutterProductPlatformDill,
          ShorebirdArtifact.dartAotRuntime,
          ShorebirdArtifact.dart2BytecodeSnapshot,
        ])
          artifact: File(artifact.name)..writeAsStringSync(artifact.name),
      };
      for (final entry in files.entries) {
        when(
          () => artifacts.getArtifactPath(artifact: entry.key),
        ).thenReturn(entry.value.path);
      }
      setVersion(ShorebirdArtifact.genSnapshotIos, '$version on "macos_arm64"');
      setVersion(
        ShorebirdArtifact.genSnapshotMacosFullReplacementArm64,
        '$version on "macos_arm64"',
      );
      setVersion(
        ShorebirdArtifact.genSnapshotMacosFullReplacementX64,
        '$version on "macos_arm64"',
      );
      setVersion(ShorebirdArtifact.dartAotRuntime, '$version on "macos_x64"');
      when(
        () => process.run(
          files[ShorebirdArtifact.dartAotRuntime]!.path,
          [files[ShorebirdArtifact.dart2BytecodeSnapshot]!.path, '--help'],
          useVendedFlutter: false,
        ),
      ).thenAnswer(
        (_) async => const ShorebirdProcessResult(
          exitCode: 0,
          stdout:
              '--[no-]shorebird-full-replacement --shorebird-host-abi '
              '--source additional.dart',
          stderr: '',
        ),
      );
    });

    test(
      'hashes the actual selected artifacts and proves compiler loading',
      () async {
        final host = await resolve();
        expect(host.toolchainVersion, version);
        expect(
          host.artifacts['engine'],
          sha256.convert(utf8.encode('iosEngineBinary')).toString(),
        );
        expect(host.artifacts.keys, ['engine', 'gen_snapshot', 'platform']);
        expect(host.toolchainProvenance.keys, [
          'dartaotruntime',
          'dart2bytecode',
        ]);
        verify(
          () => process.run(
            files[ShorebirdArtifact.dartAotRuntime]!.path,
            [files[ShorebirdArtifact.dart2BytecodeSnapshot]!.path, '--help'],
            useVendedFlutter: false,
          ),
        ).called(1);
      },
    );

    test('rejects mixed cached SDK versions', () async {
      setVersion(
        ShorebirdArtifact.genSnapshotIos,
        'Dart SDK version: 3.12.0 (other) on "macos_arm64"',
      );
      await expectLater(resolve(), throwsA(isA<ArtifactBuildException>()));
    });

    test(
      'does not discard revision or timestamp version differences',
      () async {
        setVersion(
          ShorebirdArtifact.genSnapshotIos,
          '$version different-timestamp on "macos_arm64"',
        );
        await expectLater(resolve(), throwsA(isA<ArtifactBuildException>()));
      },
    );

    test('rejects an incompatible compiler snapshot', () async {
      when(
        () => process.run(
          files[ShorebirdArtifact.dartAotRuntime]!.path,
          [files[ShorebirdArtifact.dart2BytecodeSnapshot]!.path, '--help'],
          useVendedFlutter: false,
        ),
      ).thenAnswer(
        (_) async => const ShorebirdProcessResult(
          exitCode: 255,
          stdout: '',
          stderr: 'Wrong snapshot version',
        ),
      );
      await expectLater(resolve(), throwsA(isA<ArtifactBuildException>()));
    });

    test(
      'rejects stale compiler snapshots missing required capabilities',
      () async {
        when(
          () => process.run(
            files[ShorebirdArtifact.dartAotRuntime]!.path,
            [files[ShorebirdArtifact.dart2BytecodeSnapshot]!.path, '--help'],
            useVendedFlutter: false,
          ),
        ).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stdout: 'usage --source-positions',
            stderr: '',
          ),
        );
        await expectLater(resolve(), throwsA(isA<ArtifactBuildException>()));
      },
    );

    test('rejects missing and empty artifacts before starting tools', () async {
      files[ShorebirdArtifact.iosEngineBinary]!.deleteSync();
      await expectLater(resolve(), throwsA(isA<ArtifactBuildException>()));
      files[ShorebirdArtifact.iosEngineBinary]!.writeAsStringSync('');
      await expectLater(resolve(), throwsA(isA<ArtifactBuildException>()));
      verifyZeroInteractions(process);
    });

    test(
      'hardened macOS rejects unprotected scope, x64 and local engines',
      () async {
        final env = MockShorebirdEnv();
        when(() => env.hasProtectedMacosInterpreter).thenReturn(false);
        final hardened = ToolchainSecurity(
          profile: SecurityProfile.hardened,
          toolchainId: 'sha256:${'a' * 64}',
          developmentExceptions: false,
        );
        Future<IosReplacementHost> hardenedResolve(
          EngineConfig config,
          String arch,
        ) => runScoped(
          () => resolver.resolve(targetOS: 'macos', targetArch: arch),
          values: {
            toolchainSecurityRef.overrideWith(() => hardened),
            shorebirdEnvRef.overrideWith(() => env),
            engineConfigRef.overrideWith(() => config),
            processRef.overrideWith(() => process),
          },
        );
        final failure = throwsA(isA<ArtifactBuildException>());
        await expectLater(
          hardenedResolve(const EngineConfig.empty(), 'arm64'),
          failure,
        );
        when(() => env.hasProtectedMacosInterpreter).thenReturn(true);
        await expectLater(
          hardenedResolve(const EngineConfig.empty(), 'x64'),
          failure,
        );
        await expectLater(
          hardenedResolve(
            const EngineConfig(
              localEngineSrcPath: 'engine',
              localEngine: 'release',
              localEngineHost: 'host_release',
            ),
            'arm64',
          ),
          failure,
        );
        verifyZeroInteractions(process);
      },
    );

    test(
      'scoped macOS verifies signed members before compiler use',
      () async {
        final env = MockShorebirdEnv();
        final root = Directory(p.absolute('managed'));
        final flutter = Directory(p.join(root.path, 'flutter'));
        final id = 'sha256:${'a' * 64}';
        final hardened = ToolchainSecurity(
          profile: SecurityProfile.hardened,
          toolchainId: id,
          developmentExceptions: false,
        );
        String digest(List<int> bytes) => sha256.convert(bytes).toString();
        const prefix = r'flutter_infra_release/flutter/$engine/';
        const apple =
            '${prefix}darwin-arm64-release/shorebird-interpreter-full.zip';
        const sdk = '${prefix}dart-sdk-darwin-arm64.zip';
        final members = {
          ShorebirdArtifact.macosEngineBinary: (
            'macos-full-engine',
            apple,
            'FlutterMacOS.xcframework/macos-arm64/'
                'FlutterMacOS.framework/Versions/A/FlutterMacOS',
            6,
          ),
          ShorebirdArtifact.genSnapshotMacosFullReplacementArm64: (
            'macos-full-gen-snapshot',
            apple,
            'gen_snapshot_arm64',
            2,
          ),
          ShorebirdArtifact.dartAotRuntime: (
            'dart-aot-runtime',
            sdk,
            'dart-sdk/bin/dartaotruntime',
            2,
          ),
          ShorebirdArtifact.dart2BytecodeSnapshot: (
            'dart2bytecode',
            sdk,
            'dart-sdk/bin/snapshots/dart2bytecode.dart.snapshot',
            0,
          ),
          ShorebirdArtifact.flutterProductPlatformDill: (
            'flutter-product-platform-dill',
            '${prefix}flutter_patched_sdk_product.zip',
            'flutter_patched_sdk_product/platform_strong.dill',
            0,
          ),
        };
        final catalog = File(
          p.join(root.path, 'bin/internal/artifact-catalog.v4.json'),
        )..createSync(recursive: true);
        when(() => env.hasProtectedMacosInterpreter).thenReturn(true);
        when(() => env.shorebirdRoot).thenReturn(root);
        when(() => env.flutterDirectory).thenReturn(flutter);
        when(() => env.appleBuildState).thenReturn(
          Directory(p.join(flutter.path, 'bin/cache/shorebird/state')),
        );
        when(
          () => env.artifactCatalogSha256,
        ).thenAnswer((_) => digest(catalog.readAsBytesSync()));
        for (final entry in members.entries) {
          final (tool, route, member, filetype) = entry.value;
          final relative = switch (route) {
            apple => 'bin/cache/artifacts/engine/darwin-x64-release/$member',
            sdk => 'bin/cache/$member',
            _ => 'bin/cache/artifacts/engine/common/$member',
          };
          final file = File(p.join(flutter.path, relative))
            ..createSync(recursive: true);
          files[entry.key] = file;
          if (filetype == 0) {
            file.writeAsStringSync(tool);
          } else {
            final header = ByteData(32)
              ..setUint32(0, 0xfeedfacf, Endian.little)
              ..setUint32(4, 0x0100000c, Endian.little)
              ..setUint32(12, filetype, Endian.little);
            file.writeAsBytesSync(header.buffer.asUint8List());
            if (filetype == 2 && !Platform.isWindows) {
              expect(
                Process.runSync('/bin/chmod', ['+x', file.path]).exitCode,
                0,
              );
            }
          }
          when(
            () => process.run('flutter', [
              '--no-version-check',
              'shorebird-resolve-artifacts',
              '--tool',
              tool,
              '--host',
              'darwin-arm64',
              if (entry.value.$2 == apple) ...['--target', 'arm64'],
            ], runInShell: false),
          ).thenAnswer(
            (_) async => ShorebirdProcessResult(
              exitCode: 0,
              stderr: '',
              stdout: jsonEncode({
                'toolchain_id': id,
                'catalog_sha256': digest(catalog.readAsBytesSync()),
                'host': 'darwin-arm64',
                'path': file.path,
                'sha256': digest(file.readAsBytesSync()),
                'size': file.lengthSync(),
              }),
            ),
          );
        }
        void writeCatalog() {
          final indexes = <String, List<String>>{};
          for (final entry in members.entries) {
            final (_, route, member, _) = entry.value;
            final file = files[entry.key]!;
            final hash = digest(file.readAsBytesSync());
            indexes
                .putIfAbsent(route, () => [])
                .add('F\t${file.lengthSync()}\t$hash\t$member');
          }
          final rows = <Map<String, Object?>>[];
          for (final entry in indexes.entries) {
            final bytes = utf8.encode('${(entry.value..sort()).join('\n')}\n');
            final hash = digest(bytes);
            File(p.join(flutter.path, 'bin/internal/members/$hash.tsv'))
              ..createSync(recursive: true)
              ..writeAsBytesSync(bytes);
            rows.add({
              'path': entry.key,
              'members': {'sha256': hash, 'size': bytes.length},
            });
          }
          catalog.writeAsStringSync(jsonEncode({'artifacts': rows}));
        }

        writeCatalog();
        setVersion(
          ShorebirdArtifact.genSnapshotMacosFullReplacementArm64,
          '$version on "macos_arm64"',
        );
        setVersion(
          ShorebirdArtifact.dartAotRuntime,
          '$version on "macos_arm64"',
        );
        when(
          () => process.run(
            files[ShorebirdArtifact.dartAotRuntime]!.path,
            [files[ShorebirdArtifact.dart2BytecodeSnapshot]!.path, '--help'],
            useVendedFlutter: false,
          ),
        ).thenAnswer(
          (_) async => const ShorebirdProcessResult(
            exitCode: 0,
            stderr: '',
            stdout:
                '--shorebird-full-replacement --shorebird-host-abi '
                '--source x.dart',
          ),
        );
        Future<IosReplacementHost> scoped() => runScoped(
          () => resolver.resolve(targetOS: 'macos'),
          values: {
            shorebirdEnvRef.overrideWith(() => env),
            toolchainSecurityRef.overrideWith(() => hardened),
            abiRef.overrideWith(_Arm64Host.new),
            engineConfigRef.overrideWith(EngineConfig.empty),
            processRef.overrideWith(() => process),
          },
        );
        final enginePath = files[ShorebirdArtifact.macosEngineBinary]!.path;
        if (!shorebirdAppleMountsValid(root.path, [enginePath])) {
          await expectLater(
            scoped(),
            throwsA(
              isA<CacheUpdateFailure>().having(
                (failure) => failure.message,
                'message',
                contains('must be on the boot Data volume'),
              ),
            ),
          );
          // The fixture is outside the supported mount. Exercise the signed
          // member checks separately using the mocked Flutter resolver.
          when(() => env.appleBuildState).thenReturn(null);
        }
        final host = await scoped();
        expect(host.hostAbi, hasLength(64));
        host.validateReleased(host.manifest);
        setVersion(ShorebirdArtifact.dartAotRuntime, 'Dart SDK version: wrong');
        await expectLater(scoped(), throwsA(isA<ArtifactBuildException>()));
        setVersion(
          ShorebirdArtifact.dartAotRuntime,
          '$version on "macos_arm64"',
        );
        final compiler = files[ShorebirdArtifact.dart2BytecodeSnapshot]!;
        final bytes = compiler.readAsBytesSync();
        compiler.writeAsStringSync('tampered');
        await expectLater(scoped(), throwsA(isA<ArtifactBuildException>()));
        compiler.writeAsBytesSync(bytes);
        final engine = files[ShorebirdArtifact.macosEngineBinary]!;
        final header = ByteData.sublistView(engine.readAsBytesSync())
          ..setUint32(4, 0x01000007, Endian.little);
        engine.writeAsBytesSync(header.buffer.asUint8List());
        writeCatalog();
        await expectLater(scoped(), throwsA(isA<ArtifactBuildException>()));
      },
    );

    const local = EngineConfig(
      localEngineSrcPath: 'engine',
      localEngine: 'release',
      localEngineHost: 'host_release',
    );
    const productArgs = '''
is_debug = false
flutter_runtime_mode = "release"
dart_runtime_mode = "release"
target_os = "ios"
target_cpu = "arm64"
dart_target_arch = "arm64"
use_ios_simulator = false
ios_use_simulator = false
''';
    void writeArgs(String contents) {
      File(p.join('engine', 'out', 'release', 'args.gn'))
        ..createSync(recursive: true)
        ..writeAsStringSync(contents);
    }

    test('accepts a verified local product SDK directory', () async {
      writeArgs(productArgs);
      expect((await resolve(engineConfig: local)).toolchainVersion, version);
    });

    test(
      'macOS x64 resolves only matching verified local product artifacts',
      () async {
        final product = productArgs
            .replaceAll('"arm64"', '"x64"')
            .replaceFirst('target_os = "ios"', 'target_os = "mac"');
        final args =
            '$product\ndart_enable_shorebird_interpreter = true\n'
            'shorebird_use_interpreter = false\n';
        writeArgs(args);
        final intel = await resolve(
          targetOS: 'macos',
          targetArch: 'x64',
          engineConfig: local,
        );
        expect(intel.targetArch, 'x64');
        expect(
          intel.artifacts['gen_snapshot'],
          sha256
              .convert(utf8.encode('genSnapshotMacosFullReplacementX64'))
              .toString(),
        );
        await expectLater(
          resolve(targetOS: 'macos', engineConfig: local),
          throwsA(isA<ArtifactBuildException>()),
        );
        await expectLater(
          resolve(targetArch: 'x64', engineConfig: local),
          throwsA(isA<ArtifactBuildException>()),
        );
      },
    );

    test(
      'macOS rejects hosted and mismatched local engines before tools',
      () async {
        await expectLater(
          resolve(targetOS: 'macos'),
          throwsA(isA<ArtifactBuildException>()),
        );
        final macProductArgs = productArgs.replaceFirst(
          'target_os = "ios"',
          'target_os = "mac"',
        );
        final macArgs =
            '$macProductArgs'
            '\ndart_enable_shorebird_interpreter = true\n'
            'shorebird_use_interpreter = false\n';
        for (final args in [
          productArgs,
          macArgs.replaceFirst('is_debug = false', 'is_debug = true'),
          macArgs.replaceFirst('target_cpu = "arm64"', 'target_cpu = "x64"'),
          macArgs.replaceFirst(
            'dart_target_arch = "arm64"',
            'dart_target_arch = "x64"',
          ),
          macArgs.replaceFirst(
            'dart_enable_shorebird_interpreter = true',
            'dart_enable_shorebird_interpreter = false',
          ),
          macArgs.replaceFirst(
            'shorebird_use_interpreter = false',
            'shorebird_use_interpreter = true',
          ),
          '$macArgs\ntarget_cpu = another_cpu\n',
          macArgs.replaceFirst('dart_enable_shorebird_interpreter = true', ''),
        ]) {
          writeArgs(args);
          await expectLater(
            resolve(targetOS: 'macos', engineConfig: local),
            throwsA(isA<ArtifactBuildException>()),
          );
        }
        verifyZeroInteractions(process);
        writeArgs(macArgs);
        final mac = await resolve(targetOS: 'macos', engineConfig: local);
        expect(mac.targetOS, 'macos');
        expect(
          mac.artifacts['engine'],
          sha256.convert(utf8.encode('macosEngineBinary')).toString(),
        );
      },
    );

    test(
      'rejects absent, debug, simulator and non-arm64 local metadata',
      () async {
        await expectLater(
          resolve(engineConfig: local),
          throwsA(isA<ArtifactBuildException>()),
        );
        for (final args in [
          productArgs.replaceFirst('is_debug = false', 'is_debug = true'),
          '$productArgs\nuse_ios_simulator = true\n',
          '$productArgs\ntarget_cpu = "x64"\n',
          productArgs.replaceFirst('dart_runtime_mode = "release"', ''),
        ]) {
          writeArgs(args);
          await expectLater(
            resolve(engineConfig: local),
            throwsA(isA<ArtifactBuildException>()),
          );
        }
        verifyZeroInteractions(process);
      },
    );
  });
}
