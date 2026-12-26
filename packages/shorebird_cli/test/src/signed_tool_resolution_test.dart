import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart' show NativePlatform, TestNativePlatform;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_builder/build_trace_session.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_replacement_host.dart';
import 'package:shorebird_cli/src/artifact_builder/shorebird_tracer.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/flutter_download_access.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import 'helpers.dart';
import 'mocks.dart';

void main() {
  useTempWorkingDirectory();

  group('signed CLI tools', () {
    late _Distribution canonical;
    late _Distribution diversified;
    late ProcessWrapper child;

    setUp(() {
      child = MockProcessWrapper();
      final root = Directory.systemTemp.createTempSync('shorebird-toolchains-');
      addTearDown(() => root.deleteSync(recursive: true));
      canonical = _Distribution(SecurityProfile.hardened, child, root);
      diversified = _Distribution(
        SecurityProfile.hardenedDiversified,
        child,
        root,
      );
    });

    test(
      'two same-engine callers use their own pinned Flutter and patch',
      () async {
        for (final distribution in [canonical, diversified]) {
          final patch = distribution.file('patch', executable: true);
          distribution.stubResolver(
            'patch',
            report: distribution.report(patch),
          );
          when(
            () => child.run(
              _processPath(patch.path),
              ['release', 'patch', 'diff'],
              environment: any(named: 'environment'),
            ),
          ).thenAnswer((_) async => _success);
        }

        await Future.wait([canonical.patch(), diversified.patch()]);

        for (final distribution in [canonical, diversified]) {
          distribution.verifyResolver('patch');
          verify(
            () => child.run(
              _processPath(p.join(distribution.flutterRoot.path, 'patch')),
              ['release', 'patch', 'diff'],
              environment: any(named: 'environment'),
            ),
          ).called(1);
        }
        verifyNoMoreInteractions(child);
      },
    );

    test('checks the returned patch bytes despite a current stamp', () async {
      final patch = canonical.file('patch', executable: true);
      canonical.stubResolver('patch', report: canonical.report(patch));
      File('${patch.path}.stamp').createSync();
      patch.writeAsStringSync('PATCH');

      await expectLater(
        canonical.patch(),
        throwsA(_failureContaining('does not match the verified file')),
      );
      canonical.verifyResolver('patch');
      verifyNoMoreInteractions(child);
    });

    test('rejects an escaped duplicate field before running patch', () async {
      final patch = canonical.file('patch', executable: true);
      final report = canonical.report(patch);
      final output =
          r'{"p\u0061th":"/another/patch",' + jsonEncode(report).substring(1);
      expect(jsonDecode(output), report);
      canonical.stubResolver('patch', rawOutput: output);

      await expectLater(
        canonical.patch(),
        throwsA(_failureContaining('JSON report with unique fields')),
      );
      canonical.verifyResolver('patch');
      verifyNoMoreInteractions(child);
    });

    test(
      'missing offline patch route never runs a legacy stamped tool',
      () async {
        final legacy = canonical.legacyFile('patch', 'patch');
        File('${legacy.path}.stamp').createSync();
        canonical.stubResolver(
          'patch',
          offline: true,
          error: 'No signed route tools/patch-darwin-arm64.zip',
        );

        await expectLater(
          canonical.patch(offline: true),
          throwsA(_failureContaining('No signed route')),
        );
        canonical.verifyResolver('patch', offline: true);
        verifyNoMoreInteractions(child);
      },
    );

    test('rejects a resolver report from the other security profile', () async {
      final patch = diversified.file('patch', executable: true);
      canonical.stubResolver('patch', report: diversified.report(patch));

      await expectLater(
        canonical.patch(),
        throwsA(_failureContaining('does not match the installed toolchain')),
      );
      canonical.verifyResolver('patch');
      verifyNoMoreInteractions(child);
    });

    test('rejects another catalog for the same toolchain', () async {
      final patch = canonical.file('patch', executable: true);
      canonical.stubResolver(
        'patch',
        report: {
          ...canonical.report(patch),
          'catalog_sha256': diversified.catalog,
        },
      );

      await expectLater(
        canonical.patch(),
        throwsA(_failureContaining('does not match the installed toolchain')),
      );
      canonical.verifyResolver('patch');
      verifyNoMoreInteractions(child);
    });

    test(
      'requires a distribution-pinned catalog before invoking Flutter',
      () async {
        when(() => canonical.env.artifactCatalogSha256).thenReturn(null);

        await expectLater(
          canonical.patch(),
          throwsA(_failureContaining('has no toolchain and catalog pins')),
        );
        verifyZeroInteractions(child);
      },
    );

    test('rejects file paths in another identity root', () async {
      final patch = diversified.file('patch', executable: true);
      canonical.stubResolver('patch', report: canonical.report(patch));

      await expectLater(
        canonical.patch(),
        throwsA(
          _failureContaining('outside the selected Flutter installation'),
        ),
      );
      canonical.verifyResolver('patch');
      verifyNoMoreInteractions(child);
    });

    test('passes the analyzer target and rejects a missing route', () async {
      canonical
        ..legacyFile(
          'analyze-snapshot-macos-x64',
          'engine/analyze-snapshot-macos-x64',
        )
        ..stubResolver(
          'analyze-snapshot-macos',
          target: 'x64',
          error: 'No signed analyzer for host darwin-arm64 and target x64',
        );
      await expectLater(
        canonical.run(
          () => resolveShorebirdArtifactPath(
            ShorebirdArtifact.analyzeSnapshotMacosX64,
          ),
        ),
        throwsA(_failureContaining('No signed analyzer')),
      );
      canonical.verifyResolver('analyze-snapshot-macos', target: 'x64');
      verifyNoMoreInteractions(child);
    });

    test('rejects an iOS linker outside the protected installation', () async {
      when(() => canonical.env.hasProtectedIosAotLink).thenReturn(true);
      final tool = canonical.file('ios_linker', executable: true);
      canonical.stubResolver('ios-linker', report: canonical.report(tool));
      await expectLater(
        canonical.run(resolveManagedIosLinker),
        throwsA(_failureContaining('protected iOS ARM64 installation')),
      );
      canonical.verifyResolver('ios-linker');
      verifyNoMoreInteractions(child);
    });

    test('a signed iOS claim requires offline linker verification', () async {
      when(() => canonical.env.hasProtectedIosAotLink).thenReturn(true);
      when(() => canonical.env.appleBuildState).thenReturn(
        Directory(
          p.join(canonical.flutterRoot.path, 'bin/cache/shorebird/state'),
        ),
      );
      File(p.join(canonical.root.path, '.shorebird-install/signed-ios.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{}');
      final tool =
          File(
              p.join(
                canonical.flutterRoot.path,
                'bin/cache/artifacts/engine/ios-release/ios_linker',
              ),
            )
            ..createSync(recursive: true)
            ..writeAsStringSync('fake linker');
      canonical.stubResolver(
        'ios-linker',
        report: canonical.report(tool),
        offline: true,
      );
      await expectLater(
        canonical.run(resolveManagedIosLinker),
        throwsA(
          _failureContaining(
            'signed Apple tool failed installation verification',
          ),
        ),
      );
      canonical.verifyResolver('ios-linker', offline: true);
      verifyNoMoreInteractions(child);
    });

    test('a signed macOS claim requires offline engine verification', () async {
      when(() => canonical.env.hasProtectedIosAotLink).thenReturn(false);
      when(() => canonical.env.hasProtectedMacosInterpreter).thenReturn(true);
      when(() => canonical.env.appleBuildState).thenReturn(
        Directory(
          p.join(canonical.flutterRoot.path, 'bin/cache/shorebird/state'),
        ),
      );
      File(p.join(canonical.root.path, '.shorebird-install/signed-macos.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{}');
      final engine =
          File(
              p.join(
                canonical.flutterRoot.path,
                'bin/cache/artifacts/engine/darwin-x64-release/'
                'FlutterMacOS.xcframework/macos-arm64/'
                'FlutterMacOS.framework/Versions/A/FlutterMacOS',
              ),
            )
            ..createSync(recursive: true)
            ..writeAsStringSync('fake engine');
      canonical.stubResolver(
        'macos-full-engine',
        target: 'arm64',
        report: canonical.report(engine),
        offline: true,
      );
      await expectLater(
        canonical.run(
          () => resolveShorebirdArtifactPath(
            ShorebirdArtifact.macosEngineBinary,
          ),
        ),
        throwsA(
          _failureContaining(
            'signed Apple tool failed installation verification',
          ),
        ),
      );
      canonical.verifyResolver(
        'macos-full-engine',
        target: 'arm64',
        offline: true,
      );
      verifyNoMoreInteractions(child);
    });

    test('a macOS interpreter cannot use an x64 analyzer report', () async {
      when(() => canonical.env.hasProtectedMacosInterpreter).thenReturn(true);
      when(() => canonical.env.appleBuildState).thenReturn(
        Directory(
          p.join(canonical.flutterRoot.path, 'bin/cache/shorebird/state'),
        ),
      );
      final analyzer =
          File(
              p.join(
                canonical.flutterRoot.path,
                'bin/cache/artifacts/engine/darwin-x64-release/analyze_snapshot_arm64',
              ),
            )
            ..createSync(recursive: true)
            ..writeAsStringSync('fake analyzer');
      canonical.stubResolver(
        'analyze-snapshot-macos',
        target: 'x64',
        report: canonical.report(analyzer),
      );
      await expectLater(
        canonical.run(
          () => resolveShorebirdArtifactPath(
            ShorebirdArtifact.analyzeSnapshotMacosX64,
          ),
        ),
        throwsA(_failureContaining('tool is unavailable')),
      );
      canonical.verifyResolver('analyze-snapshot-macos', target: 'x64');
      verifyNoMoreInteractions(child);
    });

    test('does not resolve an iOS linker for another producer scope', () async {
      when(() => canonical.env.hasProtectedIosAotLink).thenReturn(false);
      await expectLater(
        canonical.run(resolveManagedIosLinker),
        throwsA(_failureContaining('protected iOS ARM64 toolchain')),
      );
      verifyZeroInteractions(child);
    });

    test('rejects a changed compiler snapshot before any host probe', () async {
      final files = {
        'ios-engine': canonical.file('Flutter'),
        'ios-gen-snapshot': canonical.file('gen_snapshot', executable: true),
        'flutter-product-platform-dill': canonical.file('platform_strong.dill'),
        'dart-aot-runtime': canonical.file('dartaotruntime', executable: true),
        'dart2bytecode': canonical.file('dart2bytecode.dart.snapshot'),
      };
      for (final entry in files.entries) {
        canonical.stubResolver(
          entry.key,
          report: canonical.report(entry.value),
        );
      }
      final compiler = files['dart2bytecode']!;
      final data = compiler.readAsBytesSync();
      data[0] ^= 0xff;
      compiler.writeAsBytesSync(data);

      await expectLater(
        canonical.run(() => const IosReplacementHostResolver().resolve()),
        throwsA(_failureContaining('does not match the verified file')),
      );
      files.keys.forEach(canonical.verifyResolver);
      verifyNoMoreInteractions(child);
    });

    test('aot-tools support probe never loads a local legacy dill', () async {
      final legacy = canonical.legacyFile(
        'aot-tools',
        'engine/aot-tools.dill',
      );
      File('${legacy.path}.stamp').createSync();
      canonical.stubResolver('aot-tools', error: 'No signed aot-tools route');

      await expectLater(
        canonical.run(() => AotTools().isGeneratePatchDiffBaseSupported()),
        throwsA(_failureContaining('No signed aot-tools route')),
      );
      canonical.verifyResolver('aot-tools');
      verifyNoMoreInteractions(child);
    });
  });
}

Matcher _failureContaining(String text) => isA<CacheUpdateFailure>().having(
  (error) => error.message,
  'message',
  contains(text),
);

const _success = ShorebirdProcessResult(exitCode: 0, stdout: '', stderr: '');

String _processPath(String path) =>
    Platform.isWindows && path.contains(' ') ? '"$path"' : path;

class _Distribution {
  _Distribution(this.profile, this.child, this.root) {
    final identity = profile == SecurityProfile.hardened ? 'a' : 'b';
    final hex = identity * 64;
    catalog = (profile == SecurityProfile.hardened ? 'c' : 'd') * 64;
    toolchainId = 'sha256:$hex';
    flutterRoot = Directory(
      p.join(root.path, 'bin', 'cache', 'flutter', 'revision', hex, _host),
    )..createSync(recursive: true);
    flutter = File(p.join(flutterRoot.path, 'bin', 'flutter'));
    env = MockShorebirdEnv();
    when(() => env.flutterDirectory).thenReturn(flutterRoot);
    when(() => env.flutterBinaryFile).thenReturn(flutter);
    when(() => env.artifactCatalogSha256).thenReturn(catalog);
    when(() => env.shorebirdRoot).thenReturn(root);
    when(() => env.shorebirdEngineRevision).thenReturn('engine');
    when(() => env.flutterArtifactEnvironment).thenReturn({});
    logger = MockShorebirdLogger();
    when(() => logger.level).thenReturn(Level.verbose);
  }

  static const _host = 'darwin-arm64';
  final SecurityProfile profile;
  final ProcessWrapper child;
  final Directory root;
  late final String catalog;
  late final String toolchainId;
  late final Directory flutterRoot;
  late final File flutter;
  late final ShorebirdEnv env;
  late final ShorebirdLogger logger;

  R run<R>(R Function() body, {bool offline = false}) => runScoped(
    body,
    values: {
      abiRef.overrideWith(() => const TestDesktopAbi(Abi.macosArm64)),
      buildTraceSessionRef.overrideWith(
        () => BuildTraceSession(commandStartedAt: DateTime.now()),
      ),
      cacheRef.overrideWith(Cache.new),
      engineConfigRef,
      flutterDownloadAccessRef,
      loggerRef.overrideWith(() => logger),
      platformRef.overrideWith(
        () => TestNativePlatform(
          operatingSystem: Platform.isWindows
              ? NativePlatform.windows
              : NativePlatform.macOS,
          environment: {
            Cache.legacyAotToolsEnvironmentVariable: '1',
            if (offline) 'SHOREBIRD_ARTIFACT_OFFLINE': '1',
          },
        ),
      ),
      processRef.overrideWith(() => ShorebirdProcess(processWrapper: child)),
      shorebirdEnvRef.overrideWith(() => env),
      shorebirdTracerRef.overrideWith(ShorebirdTracer.new),
      toolchainSecurityRef.overrideWith(
        () => ToolchainSecurity(
          profile: profile,
          toolchainId: toolchainId,
          developmentExceptions: false,
          releaseRoot: 'YQ==',
          diversificationProfileId: profile == SecurityProfile.hardened
              ? null
              : 'sha256:${'e' * 64}',
        ),
      ),
    },
  );

  Future<void> patch({bool offline = false}) => run(
    () => PatchExecutable().run(
      releaseArtifactPath: 'release',
      patchArtifactPath: 'patch',
      diffPath: 'diff',
    ),
    offline: offline,
  );

  File file(String name, {bool executable = false}) {
    final file = File(p.join(flutterRoot.path, name))..writeAsStringSync(name);
    if (executable && !Platform.isWindows) {
      final chmod = Process.runSync('chmod', ['+x', file.path]);
      expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
    }
    return file;
  }

  File legacyFile(String tool, String member) =>
      File(
          p.join(root.path, 'bin', 'cache', 'artifacts', tool, member),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('legacy');

  Map<String, Object> report(File file) => {
    'toolchain_id': toolchainId,
    'catalog_sha256': catalog,
    'host': _host,
    'path': file.path,
    'sha256': sha256.convert(file.readAsBytesSync()).toString(),
    'size': file.lengthSync(),
  };

  List<String> _resolverArgs(
    String name, {
    bool offline = false,
    String? target,
  }) => [
    '--no-version-check',
    'shorebird-resolve-artifacts',
    '--tool',
    name,
    '--host',
    _host,
    if (target != null) ...['--target', target],
    if (offline) '--offline',
  ];

  void stubResolver(
    String name, {
    Map<String, Object>? report,
    String? rawOutput,
    String? error,
    bool offline = false,
    String? target,
  }) {
    when(
      () => child.run(
        _processPath(flutter.path),
        _resolverArgs(name, offline: offline, target: target),
        environment: any(named: 'environment'),
      ),
    ).thenAnswer(
      (_) async => ShorebirdProcessResult(
        exitCode: error == null ? 0 : 1,
        stdout: rawOutput ?? (report == null ? '' : jsonEncode(report)),
        stderr: error ?? '',
      ),
    );
  }

  void verifyResolver(String name, {bool offline = false, String? target}) {
    verify(
      () => child.run(
        _processPath(flutter.path),
        _resolverArgs(name, offline: offline, target: target),
        environment: any(named: 'environment'),
      ),
    ).called(1);
  }
}
