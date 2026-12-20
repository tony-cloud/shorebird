import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:mocktail/mocktail.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/commands/release/release.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/engine_config.dart';
import 'package:shorebird_cli/src/executables/ios_linker.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart' as cli_platform;
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:test/test.dart';

import '../../helpers.dart';
import '../../mocks.dart';

const _head =
    '#osb-link-info 2\n'
    'id\tsnapshot_hash\taaaa\n'
    'id\tfeatures\tproduct arm64 ios\n'
    'meta\ttext_image_size\t4096\n';

void main() {
  useTempWorkingDirectory();
  group('IosReleaser aot-link', () {
    late ArgResults argResults;
    late ArtifactBuilder artifactBuilder;
    late ArtifactManager artifactManager;
    late IosLinker iosLinker;
    late ShorebirdLogger logger;
    late ShorebirdEnv shorebirdEnv;
    late TestNativePlatform platform;
    late Directory projectRoot;
    late Directory xcarchive;
    late IosReleaser releaser;
    late Map<String, Object?> options;
    final textSha = sha256.convert(utf8.encode('text')).toString();
    ShorebirdYaml yaml({String mode = runtimeModeIosAotLink, int? protocol}) =>
        ShorebirdYaml(
          appId: 'app',
          aotPatchRuntimeMode: mode,
          selectionProtocol: protocol,
        );

    R runWithOverrides<R>(R Function() body) => runScoped(
      body,
      values: {
        artifactBuilderRef.overrideWith(() => artifactBuilder),
        artifactManagerRef.overrideWith(() => artifactManager),
        engineConfigRef,
        iosLinkerRef.overrideWith(() => iosLinker),
        loggerRef.overrideWith(() => logger),
        cli_platform.platformRef.overrideWith(() => platform),
        shorebirdEnvRef.overrideWith(() => shorebirdEnv),
      },
    );

    setUpAll(() {
      registerFallbackValue(ReleasePlatform.ios);
      registerFallbackValue(Directory(''));
    });

    setUp(() {
      options = {'patch-signing': true};
      argResults = MockArgResults();
      artifactBuilder = MockArtifactBuilder();
      artifactManager = MockArtifactManager();
      iosLinker = MockIosLinker();
      logger = MockShorebirdLogger();
      shorebirdEnv = MockShorebirdEnv();
      platform = TestNativePlatform(environment: {});
      projectRoot = Directory.systemTemp.createTempSync();
      xcarchive = Directory(p.join(projectRoot.path, 'build', 'ios', 'archive'))
        ..createSync(recursive: true);

      when(() => argResults.rest).thenReturn([]);
      when(() => argResults.options).thenReturn(['aot-link-dd-max-bytes']);
      when(() => argResults.wasParsed(any())).thenAnswer(
        (i) => options.containsKey(i.positionalArguments.single),
      );
      when(() => argResults[any()]).thenAnswer(
        (i) => options[i.positionalArguments.single as String],
      );
      when(
        () => shorebirdEnv.getShorebirdProjectRoot(),
      ).thenReturn(projectRoot);
      when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(yaml());
      when(() => iosLinker.toolPath).thenReturn('/tools/ios_linker.dart');
      when(
        () => iosLinker.requireToolPath(),
      ).thenReturn('/tools/ios_linker.dart');
      when(() => artifactManager.getXcarchiveDirectory()).thenReturn(xcarchive);
      final app = Directory(
        p.join(xcarchive.path, 'Products', 'Applications', 'Runner.app'),
      );
      when(
        () => artifactManager.getIosAppDirectory(
          xcarchiveDirectory: any(named: 'xcarchiveDirectory'),
        ),
      ).thenReturn(app);
      when(
        () => iosLinker.info(
          base: any(named: 'base'),
          baseLink: any(named: 'baseLink'),
        ),
      ).thenAnswer(
        (_) async => IosSnapshotInfo(
          format: 'macho',
          textSize: 4096,
          textSha256: textSha,
        ),
      );

      // What a release build leaves behind.
      final shorebird = Directory(
        p.join(projectRoot.path, 'build', 'ios', 'shorebird'),
      )..createSync(recursive: true);
      File(p.join(shorebird.path, 'App.link')).writeAsStringSync(_head);
      File(p.join(app.path, 'Frameworks', 'App.framework', 'App'))
        ..createSync(recursive: true)
        ..writeAsStringSync('macho');

      releaser = IosReleaser(argResults: argResults, flavor: null, target: null)
        ..aotLinkKernel = (File(p.join(projectRoot.path, 'app.dill'))
          ..writeAsStringSync('kernel'));
    });

    test('is selected by shorebird.yaml', () {
      expect(runWithOverrides(() => releaser.usesAotLink), isTrue);
      when(
        () => shorebirdEnv.getShorebirdYaml(),
      ).thenReturn(yaml(mode: 'native-aot'));
      expect(runWithOverrides(() => releaser.usesAotLink), isFalse);
    });

    group('assembleAotLinkSupplement', () {
      test(
        'stores the sidecar, kernel and release binary with their hashes',
        () async {
          final dir = await runWithOverrides(
            () => releaser.assembleAotLinkSupplement(),
          );
          // Outside flutter_tools' output directory.
          expect(p.basename(dir.path), 'aot_link');
          expect(dir.path, isNot(contains(p.join('ios', 'shorebird'))));
          final supplement = AotLinkSupplement.verify(dir);
          expect(supplement.releaseTextSha256, textSha);
          expect(supplement.usesDd, isFalse);
          expect(
            supplement.files.keys,
            unorderedEquals(['App.link', 'app.dill', 'App.macho']),
          );
          expect(
            File(p.join(dir.path, 'App.macho')).readAsStringSync(),
            'macho',
          );
        },
      );

      test(
        'includes App.dd and the packages only when DD was enabled',
        () async {
          options['aot-link-dd-max-bytes'] = '10000';
          File(p.join(projectRoot.path, 'pubspec.yaml')).writeAsStringSync(
            'name: my_app\n',
          );
          File(
            p.join(projectRoot.path, 'build', 'ios', 'shorebird', 'App.dd'),
          ).writeAsStringSync('# DD\nfoo\n');
          final dir = await runWithOverrides(
            () => releaser.assembleAotLinkSupplement(),
          );
          final supplement = AotLinkSupplement.verify(dir);
          expect(supplement.usesDd, isTrue);
          expect(supplement.ddMaxBytes, 10000);
          expect(supplement.ddPackages, ['my_app']);
        },
      );

      test(
        'a stale App.dd without DD is an error, not a silent inclusion',
        () async {
          File(
            p.join(projectRoot.path, 'build', 'ios', 'shorebird', 'App.dd'),
          ).writeAsStringSync('stale');
          await expectLater(
            () => runWithOverrides(() => releaser.assembleAotLinkSupplement()),
            throwsA(isA<ProcessExit>()),
          );
          verify(() => logger.err(any(that: contains('stale')))).called(1);
        },
      );

      test('a missing sidecar names the engine as the likely cause', () async {
        File(
          p.join(projectRoot.path, 'build', 'ios', 'shorebird', 'App.link'),
        ).deleteSync();
        await expectLater(
          () => runWithOverrides(() => releaser.assembleAotLinkSupplement()),
          throwsA(isA<ProcessExit>()),
        );
        verify(
          () => logger.err(any(that: contains('engine too old'))),
        ).called(1);
      });
    });

    test('binds the supplement to its published release', () async {
      final directory = await runWithOverrides(
        releaser.assembleAotLinkSupplement,
      );
      runWithOverrides(
        () => releaser.stampSupplement(directory, 12, '1.0.0+1'),
      );
      final supplement = AotLinkSupplement.verify(directory);
      expect(supplement.releaseId, 12);
      expect(supplement.appBuildId, '1.0.0+1');
    });

    group('assertArgsAreValid', () {
      setUp(() {
        when(() => argResults['flutter-version']).thenReturn('latest');
      });

      Future<void> run() => runWithOverrides(releaser.assertArgsAreValid);

      test('protocol 3 uses the managed tool without a local path', () async {
        releaser.publicationSelectionProtocol = 3;
        options['codesign'] = true;
        when(() => iosLinker.toolPath).thenReturn(null);
        await run();
        verifyNever(() => iosLinker.toolPath);
      });

      test('protocol 3 allows an unsigned archive only for staging', () async {
        releaser.publicationSelectionProtocol = 3;
        options
          ..['codesign'] = false
          ..['stage-only'] = true;
        await run();
        verifyNever(() => logger.err(any()));
      });

      for (final option in [
        'final-host',
        'authority-envelope',
        'authority-work-dir',
      ]) {
        test('refuses unsigned staging with --$option', () async {
          releaser.publicationSelectionProtocol = 3;
          options
            ..['codesign'] = false
            ..['stage-only'] = true
            ..[option] = 'unexpected';
          await expectLater(run, throwsA(isA<ProcessExit>()));
        });
      }

      test('unsigned staging still requires the managed linker', () async {
        releaser.publicationSelectionProtocol = 3;
        options
          ..['codesign'] = false
          ..['stage-only'] = true;
        platform = platform.copyWith(
          environment: {'SHOREBIRD_IOS_LINKER': '/tmp/untrusted'},
        );
        await expectLater(run, throwsA(isA<ProcessExit>()));
        verify(
          () => logger.err(any(that: contains('SHOREBIRD_IOS_LINKER'))),
        ).called(1);
      });

      test('protocol 3 requires a signed IPA', () async {
        releaser.publicationSelectionProtocol = 3;
        options['codesign'] = false;
        await expectLater(run, throwsA(isA<ProcessExit>()));
        verify(
          () => logger.err(any(that: contains('signed distribution IPA'))),
        ).called(1);
      });

      for (final variable in [
        'SHOREBIRD_IOS_LINKER',
        'SHOREBIRD_AOT_LINK_BASE',
        'SHOREBIRD_AOT_HOST_ABI',
        'FLUTTER_ENGINE',
        'SHOREBIRD_RELEASE_SCOPE',
      ]) {
        test('protocol 3 refuses an inherited $variable', () async {
          releaser.publicationSelectionProtocol = 3;
          options['codesign'] = true;
          platform = platform.copyWith(environment: {variable: 'override'});
          await expectLater(run, throwsA(isA<ProcessExit>()));
          verify(() => logger.err(any(that: contains(variable)))).called(1);
        });
      }

      test('accepts the default configuration', () async {
        await run();
        verifyNever(() => logger.err(any()));
      });

      for (final entry in {
        'obfuscation': () => options['obfuscate'] = true,
        'a missing ios_linker tool': () =>
            when(() => iosLinker.toolPath).thenReturn(null),
        'unsigned patches': () => options['patch-signing'] = false,
        'selection protocol 2': () => when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(yaml(protocol: 2)),
        'install_only verification': () =>
            when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
              ShorebirdYaml(
                appId: 'app',
                aotPatchRuntimeMode: runtimeModeIosAotLink,
                patchVerification: PatchVerification.installOnly,
              ),
            ),
      }.entries) {
        test('rejects ${entry.key}', () async {
          entry.value();
          when(
            () => argResults.wasParsed('obfuscate'),
          ).thenReturn(options['obfuscate'] == true);
          when(() => argResults['obfuscate']).thenReturn(options['obfuscate']);
          await expectLater(run, throwsA(isA<ProcessExit>()));
          verify(() => logger.err(any())).called(1);
        });
      }
    });
  });
}
