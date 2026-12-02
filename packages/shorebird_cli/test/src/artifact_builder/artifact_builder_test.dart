import 'dart:convert';
import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_builder/build_trace_session.dart';
import 'package:shorebird_cli/src/artifact_builder/shorebird_tracer.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/os/operating_system_interface.dart';
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_android_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_documentation.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import '../fakes.dart';
import '../helpers.dart';
import '../mocks.dart';

void main() {
  useTempWorkingDirectory();
  test('admittedBytecodeProfile is the scoped builder profile, null outside '
      'a command', () {
    expect(admittedBytecodeProfile, isNull);
    final profile = BytecodeProfile(path: '/p.json', id: 'sha256:${'1' * 64}');
    final builder = ArtifactBuilder();
    final scoped = {artifactBuilderRef.overrideWith(() => builder)};
    expect(runScoped(() => admittedBytecodeProfile, values: scoped), isNull);
    builder.bytecodeProfile = profile;
    expect(
      runScoped(() => admittedBytecodeProfile, values: scoped),
      same(profile),
    );
    expect(profile.digest, List.filled(32, 0x11));
  });

  group('buildEnvironment', () {
    test('is unchanged for legacy builds', () {
      expect(buildEnvironment(), isNull);
      expect(
        buildEnvironment(base64PublicKey: 'key', ddMaxBytes: 7),
        {'SHOREBIRD_PUBLIC_KEY': 'key', 'SHOREBIRD_DD_MAX_BYTES': '7'},
      );
    });

    test('adds the security variables', () {
      expect(
        buildEnvironment(
          base64PublicKey: 'key',
          security: const {
            'SHOREBIRD_SECURITY_PROFILE': 'hardened',
            'SHOREBIRD_TOOLCHAIN_ID': 'id',
          },
        ),
        {
          'SHOREBIRD_SECURITY_PROFILE': 'hardened',
          'SHOREBIRD_TOOLCHAIN_ID': 'id',
          'SHOREBIRD_PUBLIC_KEY': 'key',
        },
      );
    });
  });

  group(ArtifactBuilder, () {
    late Directory projectRoot;
    late Apple apple;
    late ArtifactManager artifactManager;
    late ShorebirdLogger logger;
    late OperatingSystemInterface operatingSystemInterface;
    late ShorebirdAndroidArtifacts shorebirdAndroidArtifacts;
    late ShorebirdArtifacts shorebirdArtifacts;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late ShorebirdProcess shorebirdProcess;
    late ShorebirdProcessResult pubGetProcessResult;
    late ArtifactBuilder builder;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          abiRef.overrideWith(() => const TestDesktopAbi()),
          appleRef.overrideWith(() => apple),
          artifactManagerRef.overrideWith(() => artifactManager),
          buildTraceSessionRef.overrideWith(
            () => BuildTraceSession(commandStartedAt: DateTime.now()),
          ),
          loggerRef.overrideWith(() => logger),
          osInterfaceRef.overrideWith(() => operatingSystemInterface),
          processRef.overrideWith(() => shorebirdProcess),
          shorebirdArtifactsRef.overrideWith(() => shorebirdArtifacts),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          toolchainSecurityRef.overrideWith(
            () => ToolchainSecurity.legacyToolchain,
          ),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
          shorebirdTracerRef.overrideWith(ShorebirdTracer.new),
          shorebirdAndroidArtifactsRef.overrideWith(
            () => shorebirdAndroidArtifacts,
          ),
        },
      );
    }

    setUpAll(() {
      registerFallbackValue(FakeShorebirdProcess());
      registerFallbackValue(Directory(''));
    });

    setUp(() {
      projectRoot = Directory.systemTemp.createTempSync();
      apple = MockApple();
      artifactManager = MockArtifactManager();
      logger = MockShorebirdLogger();
      operatingSystemInterface = MockOperatingSystemInterface();
      pubGetProcessResult = MockProcessResult();
      shorebirdAndroidArtifacts = MockShorebirdAndroidArtifacts();
      shorebirdArtifacts = MockShorebirdArtifacts();
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();
      shorebirdProcess = MockShorebirdProcess();

      // Default to a Flutter version that does not support --trace so
      // existing exact-argument verifications aren't disturbed. Tests that
      // exercise the trace path override this stub.
      when(
        () => shorebirdFlutter.resolveFlutterVersion(any()),
      ).thenAnswer((_) async => Version(3, 0, 0));

      when(
        () => shorebirdProcess.run('flutter', [
          '--no-version-check',
          'pub',
          'get',
          '--offline',
        ], useVendedFlutter: false),
      ).thenAnswer((_) async => pubGetProcessResult);
      when(
        () => pubGetProcessResult.exitCode,
      ).thenReturn(ExitCode.success.code);
      // Default stub for the `flutter build <command> -h` probe used by
      // `_supportsTraceFlag`. Returns help text that includes
      // `--shorebird-trace` so that trace tests pass when tracing is enabled.
      // Tests that need to verify the flag is NOT passed should either use a
      // Flutter version below the trace threshold (the default 3.0.0) or
      // override this stub.
      when(
        () => shorebirdProcess.run(
          'flutter',
          any(),
          runInShell: false,
        ),
      ).thenAnswer(
        (_) async => ShorebirdProcessResult(
          exitCode: ExitCode.success.code,
          stdout: '--shorebird-trace',
          stderr: '',
        ),
      );
      when(
        () => shorebirdProcess.stream(
          any(),
          any(),
          environment: any(named: 'environment'),
          runInShell: any(named: 'runInShell'),
          onStart: any(named: 'onStart'),
        ),
      ).thenAnswer((_) async => ExitCode.success.code);

      when(() => logger.progress(any())).thenReturn(MockProgress());
      when(() => logger.info(any())).thenReturn(null);
      when(
        () => operatingSystemInterface.which('flutter'),
      ).thenReturn('/path/to/flutter');
      when(() => shorebirdEnv.flutterRevision).thenReturn('1234');
      when(
        () => shorebirdEnv.buildDirectory,
      ).thenReturn(Directory(p.join(projectRoot.path, 'build')));

      when(shorebirdEnv.getShorebirdProjectRoot).thenReturn(projectRoot);

      builder = ArtifactBuilder();
    });

    void verifyCorrectFlutterPubGet(Future<void> Function() testCall) {
      group('when flutter is installed', () {
        setUp(() {
          when(
            () => operatingSystemInterface.which('flutter'),
          ).thenReturn('/path/to/flutter');
        });

        test('runs flutter pub get with system flutter', () async {
          await testCall();

          verify(
            () => shorebirdProcess.run('flutter', [
              '--no-version-check',
              'pub',
              'get',
              '--offline',
            ], useVendedFlutter: false),
          ).called(1);
        });

        test('prints error message if system flutter pub get fails', () async {
          when(() => pubGetProcessResult.exitCode).thenReturn(1);

          await testCall();

          verify(
            () => logger.warn('''
After the build, `flutter pub get` with the Flutter on your PATH failed. You may see unexpected behavior in VS Code.

Either run `flutter pub get` manually, or follow the steps in ${cannotRunInVSCodeUrl.toLink()}.
'''),
          ).called(1);
        });
      });

      group('when flutter is not installed', () {
        setUp(() {
          when(
            () => operatingSystemInterface.which('flutter'),
          ).thenReturn(null);
        });

        test('does not attempt to run flutter pub get', () async {
          await testCall();

          verifyNever(
            () => shorebirdProcess.run(
              'flutter',
              ['--no-version-check', 'pub', 'get', '--offline'],
              useVendedFlutter: false,
              runInShell: any(named: 'runInShell'),
            ),
          );
        });
      });
    }

    group('buildAppBundle', () {
      setUp(() {
        when(
          () => shorebirdAndroidArtifacts.findAab(
            project: any(named: 'project'),
            flavor: any(named: 'flavor'),
          ),
        ).thenReturn(File('app-release.aab'));
      });

      test('invokes the correct flutter build command', () async {
        await runWithOverrides(() => builder.buildAppBundle());

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            ['build', 'appbundle', '--release'],
            environment: any(named: 'environment'),
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      test('forward arguments to flutter build', () async {
        await runWithOverrides(
          () => builder.buildAppBundle(
            flavor: 'flavor',
            target: 'target',
            targetPlatforms: [Arch.arm64],
            args: ['--foo', 'bar'],
          ),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'appbundle',
              '--release',
              '--flavor=flavor',
              '--target=target',
              '--target-platform=android-arm64',
              '--foo',
              'bar',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      test(
        'onStart callback records a flow-start keyed to the child pid',
        () async {
          // Flutter needs to advertise trace support so the onStart
          // callback is wired in the first place.
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));

          // Capture the onStart callback the builder hands to
          // process.stream so we can invoke it with a fake child Process
          // carrying a known pid.
          void Function(Process)? capturedOnStart;
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              environment: any(named: 'environment'),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((invocation) async {
            capturedOnStart =
                invocation.namedArguments[#onStart] as void Function(Process)?;
            return ExitCode.success.code;
          });

          final child = MockProcess();
          when(() => child.pid).thenReturn(12345);

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'android');
            await builder.buildAppBundle();
            expect(capturedOnStart, isNotNull);
            capturedOnStart!(child);

            final flowStarts = shorebirdTracer.events
                .where((e) => e['ph'] == 's')
                .toList();
            expect(flowStarts, hasLength(1));
            expect(flowStarts.single['id'], 12345);
            expect(flowStarts.single['cat'], 'flow');
          });
        },
      );

      test('adds --trace when Flutter supports build tracing', () async {
        when(
          () => shorebirdFlutter.resolveFlutterVersion(any()),
        ).thenAnswer((_) async => Version(3, 41, 7));

        await runWithOverrides(() async {
          await builder.prepareBuildTrace(platform: 'android');
          await builder.buildAppBundle();
        });

        final expectedTracePath = p.join(
          projectRoot.path,
          'build',
          'shorebird',
          'debug',
          'build-trace-android.json',
        );
        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'appbundle',
              '--release',
              '--shorebird-trace=$expectedTracePath',
            ],
            environment: any(named: 'environment'),
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      test('caches trace flag probe result across calls', () async {
        when(
          () => shorebirdFlutter.resolveFlutterVersion(any()),
        ).thenAnswer((_) async => Version(3, 41, 7));

        await runWithOverrides(() async {
          await builder.prepareBuildTrace(platform: 'android');
          await builder.buildAppBundle();
          await builder.buildAppBundle();
        });

        // The help probe should only be called once despite two builds.
        verify(
          () => shorebirdProcess.run(
            'flutter',
            ['build', 'appbundle', '-h', '-v'],
            runInShell: false,
          ),
        ).called(1);
      });

      test(
        'detects --shorebird-trace even though it is hidden from -h',
        () async {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
          // Flutter registers --shorebird-trace with `hide: !verboseHelp`,
          // so it only appears in verbose help. Model that: plain `-h` omits
          // the flag, `-h -v` includes it. Probing without `-v` (the
          // original bug) would miss it and silently disable tracing on
          // every supported build.
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'appbundle', '-h'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => ShorebirdProcessResult(
              exitCode: ExitCode.success.code,
              stdout: '--release',
              stderr: '',
            ),
          );
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'appbundle', '-h', '-v'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => ShorebirdProcessResult(
              exitCode: ExitCode.success.code,
              stdout: '--release\n--shorebird-trace',
              stderr: '',
            ),
          );

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'android');
            await builder.buildAppBundle();
          });

          final expectedTracePath = p.join(
            projectRoot.path,
            'build',
            'shorebird',
            'debug',
            'build-trace-android.json',
          );
          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'appbundle',
                '--release',
                '--shorebird-trace=$expectedTracePath',
              ],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        },
      );

      test('skips trace when help probe throws', () async {
        when(
          () => shorebirdFlutter.resolveFlutterVersion(any()),
        ).thenAnswer((_) async => Version(3, 41, 7));
        when(
          () => shorebirdProcess.run(
            'flutter',
            ['build', 'appbundle', '-h', '-v'],
            runInShell: false,
          ),
        ).thenThrow(Exception('process failed'));

        await runWithOverrides(() async {
          await builder.prepareBuildTrace(platform: 'android');
          await builder.buildAppBundle();
        });

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'appbundle',
              '--release',
            ],
            environment: any(named: 'environment'),
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      group('when base64PublicKey is not null', () {
        const base64PublicKey = 'base64PublicKey';

        setUp(() {
          when(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'appbundle',
                '--release',
                '--flavor=flavor',
                '--target=target',
                '--target-platform=android-arm64',
              ],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('adds the SHOREBIRD_PUBLIC_KEY to the environment', () async {
          await runWithOverrides(
            () => builder.buildAppBundle(
              flavor: 'flavor',
              target: 'target',
              targetPlatforms: [Arch.arm64],
              base64PublicKey: 'base64PublicKey',
            ),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'appbundle',
                '--release',
                '--flavor=flavor',
                '--target=target',
                '--target-platform=android-arm64',
              ],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('when securityBuildEnvironment is set', () {
        final security = {
          'SHOREBIRD_SECURITY_PROFILE': 'hardened',
          'SHOREBIRD_TOOLCHAIN_ID': 'sha256:${'0' * 64}',
        };

        setUp(() {
          builder.securityBuildEnvironment = security;
          when(
            () => shorebirdProcess.stream(
              'flutter',
              any(),
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('passes it to flutter build with the public key', () async {
          await runWithOverrides(
            () => builder.buildAppBundle(
              flavor: 'flavor',
              target: 'target',
              targetPlatforms: [Arch.arm64],
              base64PublicKey: 'base64PublicKey',
            ),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              any(),
              environment: {
                ...security,
                'SHOREBIRD_PUBLIC_KEY': 'base64PublicKey',
              },
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('when multiple artifacts are found', () {
        setUp(() {
          when(
            () => shorebirdAndroidArtifacts.findAab(
              project: any(named: 'project'),
              flavor: any(named: 'flavor'),
            ),
          ).thenThrow(
            MultipleArtifactsFoundException(
              foundArtifacts: [File('a'), File('b')],
              buildDir: 'buildDir',
            ),
          );
        });

        test('throws BuildException', () {
          expect(
            () => runWithOverrides(() => builder.buildAppBundle()),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                '''Build succeeded, but it generated multiple AABs in the build directory. (${File('a').path}, ${File('b').path})''',
              ),
            ),
          );
        });
      });

      group('when no artifacts are found', () {
        setUp(() {
          when(
            () => shorebirdAndroidArtifacts.findAab(
              project: any(named: 'project'),
              flavor: any(named: 'flavor'),
            ),
          ).thenThrow(
            const ArtifactNotFoundException(
              artifactName: 'app-release.aab',
              buildDir: 'buildDir',
            ),
          );
        });

        test('throws BuildException', () {
          expect(
            () => runWithOverrides(() => builder.buildAppBundle()),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                '''Build succeeded, but could not find the AAB in the build directory. Expected to find app-release.aab''',
              ),
            ),
          );
        });
      });

      group('after a build', () {
        group('when the build is successful', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async => ExitCode.success.code);
          });

          verifyCorrectFlutterPubGet(
            () => runWithOverrides(() => builder.buildAppBundle()),
          );

          group('when the build fails', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.software.code);
            });

            verifyCorrectFlutterPubGet(
              () => expectLater(
                () => runWithOverrides(() => builder.buildAppBundle()),
                throwsA(
                  isA<ArtifactBuildException>().having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
                ),
              ),
            );

            group('when a plugin references the legacy flutter.jar', () {
              setUp(() {
                final pluginRoot = Directory(
                  p.join(projectRoot.path, 'huawei_location'),
                );
                Directory(
                  p.join(pluginRoot.path, 'android'),
                ).createSync(recursive: true);
                File(
                  p.join(pluginRoot.path, 'android', 'build.gradle'),
                ).writeAsStringSync('compileOnly files("...flutter.jar")');
                File(
                  p.join(projectRoot.path, '.flutter-plugins-dependencies'),
                ).writeAsStringSync(
                  '{"plugins": {"android": [{"name": "huawei_location", '
                  '"path": "${pluginRoot.path.replaceAll(r'\', r'\\')}", '
                  '"native_build": true, "dependencies": []}]}}',
                );
              });

              test('prepends a targeted hint to the recommendation', () async {
                await expectLater(
                  () => runWithOverrides(() => builder.buildAppBundle()),
                  throwsA(
                    isA<ArtifactBuildException>().having(
                      (e) => e.fixRecommendation,
                      'recommendation',
                      allOf(
                        contains('legacy `flutter.jar`'),
                        contains('• huawei_location'),
                      ),
                    ),
                  ),
                );
              });
            });
          });
        });
      });
    });

    group('buildApk', () {
      setUp(() {
        when(
          () => shorebirdAndroidArtifacts.findApk(
            project: any(named: 'project'),
            flavor: any(named: 'flavor'),
          ),
        ).thenReturn(File('app-release.apk'));
      });

      test('invokes the correct flutter build command', () async {
        await runWithOverrides(() => builder.buildApk());

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            ['build', 'apk', '--release'],
            environment: any(named: 'environment'),
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      test('forward arguments to flutter build', () async {
        await runWithOverrides(
          () => builder.buildApk(
            flavor: 'flavor',
            target: 'target',
            targetPlatforms: [Arch.arm64],
            args: ['--foo', 'bar'],
          ),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'apk',
              '--release',
              '--flavor=flavor',
              '--target=target',
              '--target-platform=android-arm64',
              '--foo',
              'bar',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      group('when Flutter supports build tracing', () {
        setUp(() {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
        });

        test(
          'passes --trace with a path under build/shorebird/debug',
          () async {
            await runWithOverrides(() async {
              await builder.prepareBuildTrace(platform: 'android');
              await builder.buildApk();
            });

            final expectedTracePath = p.join(
              projectRoot.path,
              'build',
              'shorebird',
              'debug',
              'build-trace-android.json',
            );
            verify(
              () => shorebirdProcess.stream(
                'flutter',
                [
                  'build',
                  'apk',
                  '--release',
                  '--shorebird-trace=$expectedTracePath',
                ],
                environment: any(named: 'environment'),
                runInShell: false,
                onStart: any(named: 'onStart'),
              ),
            ).called(1);
            expect(
              Directory(p.dirname(expectedTracePath)).existsSync(),
              isTrue,
            );
          },
        );

        test(
          'writes a summary JSON next to a trace file Flutter produced',
          () async {
            final traceFile = File(
              p.join(
                projectRoot.path,
                'build',
                'shorebird',
                'debug',
                'build-trace-android.json',
              ),
            );
            // Simulate Flutter writing the trace: create the file just before
            // the build command would return.
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                environment: any(named: 'environment'),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async {
              traceFile.parent.createSync(recursive: true);
              traceFile.writeAsStringSync(
                jsonEncode([
                  {
                    'ph': 'X',
                    'name': 'pre-gradle setup',
                    'cat': 'flutter',
                    'ts': 1000,
                    'dur': 100,
                    'pid': 1,
                    'tid': 1,
                  },
                  {
                    'ph': 'X',
                    'name': 'gradle assembleRelease',
                    'cat': 'gradle',
                    'ts': 1100,
                    'dur': 3_000_000,
                    'pid': 1,
                    'tid': 2,
                  },
                  {
                    'ph': 'X',
                    'name': 'kernel_snapshot_program',
                    'cat': 'assemble',
                    'ts': 2000,
                    'dur': 500_000,
                    'pid': 1,
                    'tid': 3,
                  },
                  {
                    'ph': 'X',
                    'name': 'android_aot',
                    'cat': 'assemble',
                    'ts': 500000,
                    'dur': 200_000,
                    'pid': 1,
                    'tid': 3,
                  },
                  {
                    'ph': 'X',
                    'name': 'flutter build apk',
                    'cat': 'flutter',
                    'ts': 1000,
                    'dur': 3_000_100,
                    'pid': 1,
                    'tid': 1,
                  },
                ]),
              );
              return ExitCode.success.code;
            });

            await runWithOverrides(() async {
              await builder.prepareBuildTrace(platform: 'android');
              await builder.buildApk();
              builder.writeBuildTraceSummary();
            });

            final summaryFile = File(
              p.join(
                p.dirname(traceFile.path),
                'build-trace-android-summary.json',
              ),
            );
            expect(summaryFile.existsSync(), isTrue);
            final summary =
                jsonDecode(summaryFile.readAsStringSync())
                    as Map<String, Object?>;
            expect(summary['platform'], 'android');
            expect(summary['version'], 9);
            // 500ms kernel + 200ms aot
            expect((summary['dart']! as Map)['totalMs'], 700);
            expect(summary['flutterBuildMs'], 3000);
            expect(summary['shorebirdOverheadMs'], isNonNegative);
            final dart = summary['dart']! as Map<String, Object?>;
            expect(dart['kernelSnapshotMs'], 500);
            expect(dart['genSnapshotMs'], 200);
            final assemble =
                summary['flutterAssemble']! as Map<String, Object?>;
            expect(assemble['targetCount'], 2);
            expect(summary['android'], isA<Map<String, Object?>>());
            expect(summary.containsKey('ios'), isFalse);
          },
        );
      });

      group('when base64PublicKey is not null', () {
        const base64PublicKey = 'base64PublicKey';

        setUp(() {
          when(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'apk',
                '--release',
                '--flavor=flavor',
                '--target=target',
                '--target-platform=android-arm64',
              ],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('adds the SHOREBIRD_PUBLIC_KEY to the environment', () async {
          await runWithOverrides(
            () => builder.buildApk(
              flavor: 'flavor',
              target: 'target',
              targetPlatforms: [Arch.arm64],
              base64PublicKey: 'base64PublicKey',
            ),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'apk',
                '--release',
                '--flavor=flavor',
                '--target=target',
                '--target-platform=android-arm64',
              ],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('when multiple artifacts are found', () {
        setUp(() {
          when(
            () => shorebirdAndroidArtifacts.findApk(
              project: any(named: 'project'),
              flavor: any(named: 'flavor'),
            ),
          ).thenThrow(
            MultipleArtifactsFoundException(
              foundArtifacts: [File('a'), File('b')],
              buildDir: 'buildDir',
            ),
          );
        });

        test('throws BuildException', () {
          expect(
            () => runWithOverrides(() => builder.buildApk()),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                '''Build succeeded, but it generated multiple APKs in the build directory. (${File('a').path}, ${File('b').path})''',
              ),
            ),
          );
        });
      });

      group('when no artifacts are found', () {
        setUp(() {
          when(
            () => shorebirdAndroidArtifacts.findApk(
              project: any(named: 'project'),
              flavor: any(named: 'flavor'),
            ),
          ).thenThrow(
            const ArtifactNotFoundException(
              artifactName: 'app-release.aab',
              buildDir: 'buildDir',
            ),
          );
        });

        test('throws BuildException', () {
          expect(
            () => runWithOverrides(() => builder.buildApk()),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                '''Build succeeded, but could not find the APK in the build directory. Expected to find app-release.aab''',
              ),
            ),
          );
        });
      });

      group('after a build', () {
        group('when the build is successful', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async => ExitCode.success.code);
          });

          verifyCorrectFlutterPubGet(
            () => runWithOverrides(() => builder.buildApk()),
          );

          group('when the build fails', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.software.code);
            });

            verifyCorrectFlutterPubGet(
              () => expectLater(
                () => runWithOverrides(() => builder.buildApk()),
                throwsA(
                  isA<ArtifactBuildException>().having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
                ),
              ),
            );
          });
        });
      });
    });

    group('buildAar', () {
      const buildNumber = '1.0';

      test(
        'skips --shorebird-trace when help probe shows no support',
        () async {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'aar', '-h', '-v'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => const ShorebirdProcessResult(
              exitCode: 0,
              stdout: 'no trace flag here',
              stderr: '',
            ),
          );

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'android');
            await builder.buildAar(buildNumber: buildNumber);
          });

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'aar',
                '--no-debug',
                '--no-profile',
                '--build-number=1.0',
              ],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        },
      );

      test('invokes the correct flutter build command', () async {
        await runWithOverrides(
          () => builder.buildAar(buildNumber: buildNumber),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'aar',
              '--no-debug',
              '--no-profile',
              '--build-number=1.0',
            ],
            environment: any(named: 'environment'),
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      test('forward arguments to flutter build', () async {
        await runWithOverrides(
          () => builder.buildAar(
            buildNumber: buildNumber,
            targetPlatforms: [Arch.arm64],
            args: ['--foo', 'bar'],
          ),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'aar',
              '--no-debug',
              '--no-profile',
              '--build-number=1.0',
              '--target-platform=android-arm64',
              '--foo',
              'bar',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      group('when base64PublicKey is not null', () {
        const base64PublicKey = 'base64PublicKey';

        test('adds the SHOREBIRD_PUBLIC_KEY to the environment', () async {
          await runWithOverrides(
            () => builder.buildAar(
              buildNumber: buildNumber,
              base64PublicKey: 'base64PublicKey',
            ),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'aar',
                '--no-debug',
                '--no-profile',
                '--build-number=1.0',
              ],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('after a build', () {
        group('when the build is successful', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async => ExitCode.success.code);
          });

          verifyCorrectFlutterPubGet(
            () async => runWithOverrides(
              () => builder.buildAar(buildNumber: buildNumber),
            ),
          );

          group('when the build fails', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.software.code);
            });

            verifyCorrectFlutterPubGet(
              () async => expectLater(
                () async => runWithOverrides(
                  () => builder.buildAar(buildNumber: buildNumber),
                ),
                throwsA(
                  isA<ArtifactBuildException>().having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
                ),
              ),
            );
          });
        });
      });
    });

    group('buildLinuxApp', () {
      late Directory linuxBundleDirectory;

      setUp(() {
        linuxBundleDirectory = Directory(
          p.join(
            projectRoot.path,
            'build',
            'linux',
            'x64',
            'release',
            'bundle',
          ),
        );
        when(
          () => artifactManager.linuxBundleDirectory,
        ).thenReturn(linuxBundleDirectory);
        when(
          () => shorebirdProcess.stream('flutter', [
            'build',
            'linux',
            '--release',
          ], runInShell: any(named: 'runInShell')),
        ).thenAnswer((_) async => ExitCode.success.code);
      });

      test(
        'skips --shorebird-trace when help probe shows no support',
        () async {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'linux', '-h', '-v'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => const ShorebirdProcessResult(
              exitCode: 0,
              stdout: 'no trace flag here',
              stderr: '',
            ),
          );

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'linux');
            await builder.buildLinuxApp();
          });

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'linux',
                '--release',
              ],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        },
      );

      group('when flutter build fails', () {
        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.software.code);
        });

        test('throws ArtifactBuildException', () async {
          expect(
            () => runWithOverrides(() => builder.buildLinuxApp()),
            throwsA(
              isA<ArtifactBuildException>()
                  .having(
                    (e) => e.message,
                    'message',
                    equals('''
Failed to build linux app.
Command: flutter build linux --release
Reason: Exited with code 70.'''),
                  )
                  .having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
            ),
          );
        });
      });

      group('when target is provided', () {
        test('forwards target to flutter command', () async {
          await runWithOverrides(
            () => builder.buildLinuxApp(target: 'target.dart'),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'linux',
                '--release',
                '--target=target.dart',
              ],
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('when flutter build succeeds', () {
        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('completes', () async {
          await expectLater(
            runWithOverrides(() => builder.buildLinuxApp()),
            completes,
          );
        });
      });

      group('when public key is provided', () {
        const publicKey = 'publicKey';

        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              environment: any(named: 'environment'),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('provides public key as environment variable', () async {
          await runWithOverrides(
            () => builder.buildLinuxApp(base64PublicKey: publicKey),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'linux', '--release'],
              environment: {'SHOREBIRD_PUBLIC_KEY': publicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });
    });

    group('buildMacos', () {
      late File appDill;
      setUp(() {
        when(
          () => shorebirdProcess.stream(
            any(),
            any(),
            environment: any(named: 'environment'),
            runInShell: any(named: 'runInShell'),
            onStart: any(named: 'onStart'),
          ),
        ).thenAnswer((_) async {
          appDill =
              File(
                  p.join(
                    projectRoot.path,
                    '.dart_tool',
                    'flutter_build',
                    'h',
                    'app.dill',
                  ),
                )
                ..createSync(recursive: true)
                ..setLastModifiedSync(
                  DateTime.now().add(const Duration(seconds: 10)),
                );

          return ExitCode.success.code;
        });
      });

      test(
        'skips --shorebird-trace when help probe shows no support',
        () async {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'macos', '-h', '-v'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => const ShorebirdProcessResult(
              exitCode: 0,
              stdout: 'no trace flag here',
              stderr: '',
            ),
          );

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'macos');
            await builder.buildMacos();
          });

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'macos',
                '--release',
              ],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        },
      );

      group('when .dart_tool directory exists', () {
        late File packageConfig;
        late File buildRunnerCache;
        late File versionFile;
        late File buildCache;
        setUp(() {
          File dartToolFile(List<String> parts) => File(
            p.joinAll([projectRoot.path, '.dart_tool', ...parts]),
          )..createSync(recursive: true);
          packageConfig = dartToolFile(['package_config.json']);
          buildRunnerCache = dartToolFile([
            'build',
            'entrypoint',
            'build.dart',
          ]);
          versionFile = dartToolFile(['version']);
          buildCache = dartToolFile(['flutter_build', 'a.stamp']);
        });

        test('deletes the flutter_build cache before building', () async {
          await runWithOverrides(builder.buildMacos);
          expect(buildCache.existsSync(), isFalse);
        });

        test('deletes .dart_tool/version so pub get re-runs', () async {
          await runWithOverrides(builder.buildMacos);
          expect(versionFile.existsSync(), isFalse);
        });

        test('keeps the rest of .dart_tool', () async {
          await runWithOverrides(builder.buildMacos);
          expect(packageConfig.existsSync(), isTrue);
          expect(buildRunnerCache.existsSync(), isTrue);
        });
      });

      group('with default arguments', () {
        test('invokes flutter build with an export options plist', () async {
          final result = await runWithOverrides(builder.buildMacos);

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'macos', '--release'],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
          expect(result.kernelFile.path, equals(appDill.path));
        });
      });

      group('when base64PublicKey is not null', () {
        const base64PublicKey = 'base64PublicKey';

        test('adds the SHOREBIRD_PUBLIC_KEY to the environment', () async {
          await runWithOverrides(
            () => builder.buildMacos(base64PublicKey: base64PublicKey),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'macos', '--release'],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      test('forwards extra arguments to flutter build', () async {
        await runWithOverrides(
          () => builder.buildMacos(
            codesign: false,
            flavor: 'flavor',
            target: 'target.dart',
            args: ['--foo', 'bar'],
          ),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'macos',
              '--release',
              '--flavor=flavor',
              '--target=target.dart',
              '--no-codesign',
              '--foo',
              'bar',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      group('when the build fails', () {
        group('with non-zero exit code', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async => ExitCode.software.code);
          });

          test('throws ArtifactBuildException', () {
            expect(
              () => runWithOverrides(() => builder.buildMacos(codesign: false)),
              throwsA(
                isA<ArtifactBuildException>().having(
                  (e) => e.fixRecommendation,
                  'recommendation',
                  startsWith(
                    ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                      '',
                    ).substring(0, 80),
                  ),
                ),
              ),
            );
          });
        });
      });

      group('when an app.dill file is not found in build stdout', () {
        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('throws ArtifactBuildException', () {
          expect(
            () => runWithOverrides(() => builder.buildMacos(codesign: false)),
            throwsA(
              isA<ArtifactBuildException>()
                  .having(
                    (e) => e.message,
                    'message',
                    'Unable to find app.dill file.',
                  )
                  .having(
                    (e) => e.fixRecommendation,
                    'fixRecommendation',
                    '''Please file a bug at https://github.com/tony-cloud/shorebird/issues/new with the logs for this command.''',
                  ),
            ),
          );
        });
      });

      group('after a build', () {
        group('when the build is successful', () {
          verifyCorrectFlutterPubGet(
            () async =>
                runWithOverrides(() => builder.buildMacos(codesign: false)),
          );

          group('when the build fails', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.software.code);
            });

            verifyCorrectFlutterPubGet(
              () async => expectLater(
                () async =>
                    runWithOverrides(() => builder.buildMacos(codesign: false)),
                throwsA(isA<ArtifactBuildException>()),
              ),
            );
          });
        });
      });
    });

    group('buildIpa', () {
      late File appDill;
      setUp(() {
        when(
          () => shorebirdProcess.stream(
            any(),
            any(),
            environment: any(named: 'environment'),
            runInShell: any(named: 'runInShell'),
            onStart: any(named: 'onStart'),
          ),
        ).thenAnswer((_) async {
          appDill =
              File(
                  p.join(
                    projectRoot.path,
                    '.dart_tool',
                    'flutter_build',
                    'h',
                    'app.dill',
                  ),
                )
                ..createSync(recursive: true)
                ..setLastModifiedSync(
                  DateTime.now().add(const Duration(seconds: 10)),
                );

          return ExitCode.success.code;
        });
      });

      group('when .dart_tool directory exists', () {
        late File packageConfig;
        late File buildRunnerCache;
        late File versionFile;
        late File buildCache;
        setUp(() {
          File dartToolFile(List<String> parts) => File(
            p.joinAll([projectRoot.path, '.dart_tool', ...parts]),
          )..createSync(recursive: true);
          packageConfig = dartToolFile(['package_config.json']);
          buildRunnerCache = dartToolFile([
            'build',
            'entrypoint',
            'build.dart',
          ]);
          versionFile = dartToolFile(['version']);
          buildCache = dartToolFile(['flutter_build', 'a.stamp']);
        });

        test('deletes the flutter_build cache before building', () async {
          await runWithOverrides(builder.buildIpa);
          expect(buildCache.existsSync(), isFalse);
        });

        test('deletes .dart_tool/version so pub get re-runs', () async {
          await runWithOverrides(builder.buildIpa);
          expect(versionFile.existsSync(), isFalse);
        });

        test('keeps the rest of .dart_tool', () async {
          await runWithOverrides(builder.buildIpa);
          expect(packageConfig.existsSync(), isTrue);
          expect(buildRunnerCache.existsSync(), isTrue);
        });

        test('ignores app.dill files outside flutter_build', () async {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              environment: any(named: 'environment'),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async {
            File(p.join(projectRoot.path, '.dart_tool', 'build', 'app.dill'))
              ..createSync(recursive: true)
              ..setLastModifiedSync(
                DateTime.now().add(const Duration(seconds: 10)),
              );
            return ExitCode.success.code;
          });

          await expectLater(
            () => runWithOverrides(builder.buildIpa),
            throwsA(
              isA<ArtifactBuildException>().having(
                (e) => e.message,
                'message',
                'Unable to find app.dill file.',
              ),
            ),
          );
        });
      });

      group('with default arguments', () {
        test('invokes flutter build with an export options plist', () async {
          final result = await runWithOverrides(builder.buildIpa);

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'ipa', '--release'],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
          expect(result.kernelFile.path, equals(appDill.path));
        });
      });

      group('when base64PublicKey is not null', () {
        const base64PublicKey = 'base64PublicKey';

        test('adds the SHOREBIRD_PUBLIC_KEY to the environment', () async {
          await runWithOverrides(
            () => builder.buildIpa(base64PublicKey: base64PublicKey),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'ipa', '--release'],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      test('forwards extra arguments to flutter build', () async {
        await runWithOverrides(
          () => builder.buildIpa(
            codesign: false,
            flavor: 'flavor',
            target: 'target.dart',
            args: ['--foo', 'bar'],
          ),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'ipa',
              '--release',
              '--flavor=flavor',
              '--target=target.dart',
              '--no-codesign',
              '--foo',
              'bar',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      group('when Flutter supports build tracing', () {
        setUp(() {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
        });

        test(
          'passes --trace with a path under build/shorebird/debug',
          () async {
            await runWithOverrides(() async {
              await builder.prepareBuildTrace(platform: 'ios');
              await builder.buildIpa();
            });

            final expectedTracePath = p.join(
              projectRoot.path,
              'build',
              'shorebird',
              'debug',
              'build-trace-ios.json',
            );
            verify(
              () => shorebirdProcess.stream(
                'flutter',
                [
                  'build',
                  'ipa',
                  '--release',
                  '--shorebird-trace=$expectedTracePath',
                ],
                environment: any(named: 'environment'),
                runInShell: false,
                onStart: any(named: 'onStart'),
              ),
            ).called(1);
            expect(
              Directory(p.dirname(expectedTracePath)).existsSync(),
              isTrue,
            );
          },
        );
      });

      group('when the build fails', () {
        group('with non-zero exit code', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async => ExitCode.software.code);
          });

          test('throws ArtifactBuildException', () {
            expect(
              () => runWithOverrides(() => builder.buildIpa(codesign: false)),
              throwsA(
                isA<ArtifactBuildException>().having(
                  (e) => e.fixRecommendation,
                  'recommendation',
                  startsWith(
                    ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                      '',
                    ).substring(0, 80),
                  ),
                ),
              ),
            );
          });
        });
      });

      group('when an app.dill file is not found', () {
        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('throws ArtifactBuildException', () {
          expect(
            () => runWithOverrides(() => builder.buildIpa(codesign: false)),
            throwsA(
              isA<ArtifactBuildException>()
                  .having(
                    (e) => e.message,
                    'message',
                    'Unable to find app.dill file.',
                  )
                  .having(
                    (e) => e.fixRecommendation,
                    'fixRecommendation',
                    '''Please file a bug at https://github.com/tony-cloud/shorebird/issues/new with the logs for this command.''',
                  ),
            ),
          );
        });
      });

      group('after a build', () {
        group('when the build is successful', () {
          verifyCorrectFlutterPubGet(
            () async =>
                runWithOverrides(() => builder.buildIpa(codesign: false)),
          );

          group('when the build fails', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.software.code);
            });

            verifyCorrectFlutterPubGet(
              () async => expectLater(
                () async =>
                    runWithOverrides(() => builder.buildIpa(codesign: false)),
                throwsA(
                  isA<ArtifactBuildException>().having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
                ),
              ),
            );
          });
        });
      });
    });

    group('buildIosFramework', () {
      late File appDill;
      setUp(() {
        when(
          () => shorebirdProcess.stream(
            any(),
            any(),
            environment: any(named: 'environment'),
            runInShell: any(named: 'runInShell'),
            onStart: any(named: 'onStart'),
          ),
        ).thenAnswer((_) async {
          appDill =
              File(
                  p.join(
                    projectRoot.path,
                    '.dart_tool',
                    'flutter_build',
                    'h',
                    'app.dill',
                  ),
                )
                ..createSync(recursive: true)
                ..setLastModifiedSync(
                  DateTime.now().add(const Duration(seconds: 10)),
                );

          return ExitCode.success.code;
        });
      });

      test(
        'skips --shorebird-trace when help probe shows no support',
        () async {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'ios-framework', '-h', '-v'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => const ShorebirdProcessResult(
              exitCode: 0,
              stdout: 'no trace flag here',
              stderr: '',
            ),
          );

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'ios');
            await builder.buildIosFramework();
          });

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'ios-framework',
                '--no-debug',
                '--no-profile',
              ],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        },
      );

      group('when .dart_tool directory exists', () {
        late File packageConfig;
        late File buildRunnerCache;
        late File versionFile;
        late File buildCache;
        setUp(() {
          File dartToolFile(List<String> parts) => File(
            p.joinAll([projectRoot.path, '.dart_tool', ...parts]),
          )..createSync(recursive: true);
          packageConfig = dartToolFile(['package_config.json']);
          buildRunnerCache = dartToolFile([
            'build',
            'entrypoint',
            'build.dart',
          ]);
          versionFile = dartToolFile(['version']);
          buildCache = dartToolFile(['flutter_build', 'a.stamp']);
        });

        test('deletes the flutter_build cache before building', () async {
          await runWithOverrides(builder.buildIosFramework);
          expect(buildCache.existsSync(), isFalse);
        });

        test('deletes .dart_tool/version so pub get re-runs', () async {
          await runWithOverrides(builder.buildIosFramework);
          expect(versionFile.existsSync(), isFalse);
        });

        test('keeps the rest of .dart_tool', () async {
          await runWithOverrides(builder.buildIosFramework);
          expect(packageConfig.existsSync(), isTrue);
          expect(buildRunnerCache.existsSync(), isTrue);
        });
      });

      group('when the module has generated Xcode properties', () {
        const vendedRoot = '/shorebird/bin/cache/flutter/1234';
        late File xcconfig;
        late File exportEnvironment;

        void writeProperties({required String flutterRoot}) {
          final flutterDir = p.join(projectRoot.path, '.ios', 'Flutter');
          xcconfig = File(p.join(flutterDir, 'Generated.xcconfig'))
            ..createSync(recursive: true)
            ..writeAsStringSync('''
// This is a generated file; do not edit or check into version control.
FLUTTER_ROOT=$flutterRoot
FLUTTER_APPLICATION_PATH=${projectRoot.path}
''');
          exportEnvironment = File(
            p.join(flutterDir, 'flutter_export_environment.sh'),
          )..writeAsStringSync('export "FLUTTER_ROOT=$flutterRoot"\n');
        }

        setUp(() {
          when(
            () => shorebirdEnv.flutterDirectory,
          ).thenReturn(Directory(vendedRoot));
        });

        test('deletes them when they name another Flutter', () async {
          writeProperties(flutterRoot: '/Users/me/Developer/flutter');

          await runWithOverrides(builder.buildIosFramework);

          expect(xcconfig.existsSync(), isFalse);
          expect(exportEnvironment.existsSync(), isFalse);
        });

        test('deletes them when they name no Flutter', () async {
          writeProperties(flutterRoot: vendedRoot);
          xcconfig.writeAsStringSync('FLUTTER_APPLICATION_PATH=/app\n');

          await runWithOverrides(builder.buildIosFramework);

          expect(xcconfig.existsSync(), isFalse);
          expect(exportEnvironment.existsSync(), isFalse);
        });

        test("keeps them when they name Shorebird's Flutter", () async {
          writeProperties(flutterRoot: vendedRoot);

          await runWithOverrides(builder.buildIosFramework);

          expect(xcconfig.existsSync(), isTrue);
          expect(exportEnvironment.existsSync(), isTrue);
        });
      });

      test('invokes the correct flutter build command', () async {
        final result = await runWithOverrides(builder.buildIosFramework);

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            ['build', 'ios-framework', '--no-debug', '--no-profile'],
            environment: any(named: 'environment'),
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
        expect(result.kernelFile.path, equals(appDill.path));
      });

      test('uses the first app.dill the build produced', () async {
        late File firstAppDill;
        late File secondAppDill;
        when(
          () => shorebirdProcess.stream(
            any(),
            any(),
            environment: any(named: 'environment'),
            runInShell: any(named: 'runInShell'),
            onStart: any(named: 'onStart'),
          ),
        ).thenAnswer((_) async {
          final now = DateTime.now();
          // The earlier file sorts second by name, so the test can't pass on
          // directory listing order alone.
          secondAppDill =
              File(
                  p.join(
                    projectRoot.path,
                    '.dart_tool',
                    'flutter_build',
                    'a',
                    'app.dill',
                  ),
                )
                ..createSync(recursive: true)
                ..setLastModifiedSync(now.add(const Duration(seconds: 20)));
          firstAppDill =
              File(
                  p.join(
                    projectRoot.path,
                    '.dart_tool',
                    'flutter_build',
                    'b',
                    'app.dill',
                  ),
                )
                ..createSync(recursive: true)
                ..setLastModifiedSync(now.add(const Duration(seconds: 10)));
          return ExitCode.success.code;
        });

        final result = await runWithOverrides(builder.buildIosFramework);

        expect(result.kernelFile.path, equals(firstAppDill.path));
        expect(result.kernelFile.path, isNot(equals(secondAppDill.path)));
      });

      test('forward arguments to flutter build', () async {
        await runWithOverrides(
          () => builder.buildIosFramework(args: ['--foo', 'bar']),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'ios-framework',
              '--no-debug',
              '--no-profile',
              '--foo',
              'bar',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      test('passes the target to flutter build', () async {
        await runWithOverrides(
          () => builder.buildIosFramework(target: 'lib/main_prod.dart'),
        );

        verify(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'ios-framework',
              '--no-debug',
              '--no-profile',
              '--target=lib/main_prod.dart',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).called(1);
      });

      group('when base64PublicKey is not null', () {
        const base64PublicKey = 'base64PublicKey';

        test('adds the SHOREBIRD_PUBLIC_KEY to the environment', () async {
          await runWithOverrides(
            () => builder.buildIosFramework(base64PublicKey: 'base64PublicKey'),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'ios-framework', '--no-debug', '--no-profile'],
              environment: {'SHOREBIRD_PUBLIC_KEY': base64PublicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('after a build', () {
        group('when the build is successful', () {
          verifyCorrectFlutterPubGet(
            () => runWithOverrides(builder.buildIosFramework),
          );

          group('when no app.dill file is found in build stdout', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.success.code);
            });

            test('throws ArtifactBuildException', () {
              expect(
                () => runWithOverrides(builder.buildIosFramework),
                throwsA(
                  isA<ArtifactBuildException>()
                      .having(
                        (e) => e.message,
                        'message',
                        'Unable to find app.dill file.',
                      )
                      .having(
                        (e) => e.fixRecommendation,
                        'fixRecommendation',
                        '''Please file a bug at https://github.com/tony-cloud/shorebird/issues/new with the logs for this command.''',
                      ),
                ),
              );
            });
          });

          group('when the build fails', () {
            setUp(() {
              when(
                () => shorebirdProcess.stream(
                  any(),
                  any(),
                  runInShell: any(named: 'runInShell'),
                  onStart: any(named: 'onStart'),
                ),
              ).thenAnswer((_) async => ExitCode.software.code);
            });

            verifyCorrectFlutterPubGet(
              () => expectLater(
                () => runWithOverrides(builder.buildIosFramework),
                throwsA(
                  isA<ArtifactBuildException>().having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
                ),
              ),
            );
          });
        });
      });

      group('buildElfAotSnapshot', () {
        setUp(() {
          when(
            () => shorebirdArtifacts.getArtifactPath(
              artifact: ShorebirdArtifact.genSnapshotIos,
            ),
          ).thenReturn('gen_snapshot');
        });

        test('passes additional args to gen_snapshot', () async {
          await runWithOverrides(
            () => builder.buildElfAotSnapshot(
              appDillPath: '/app/dill/path',
              outFilePath: '/path/to/out',
              genSnapshotArtifact: ShorebirdArtifact.genSnapshotIos,
              additionalArgs: ['--foo', 'bar'],
            ),
          );

          verify(
            () => shorebirdProcess.stream(
              'gen_snapshot',
              [
                '--deterministic',
                '--snapshot-kind=app-aot-elf',
                '--elf=/path/to/out',
                '--foo',
                'bar',
                '/app/dill/path',
              ],
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });

        group('when build fails', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
                onStart: any(named: 'onStart'),
              ),
            ).thenAnswer((_) async => ExitCode.software.code);
          });

          test('throws ArtifactBuildException', () {
            expect(
              () => runWithOverrides(
                () => builder.buildElfAotSnapshot(
                  appDillPath: 'asdf',
                  outFilePath: 'asdf',
                  genSnapshotArtifact: ShorebirdArtifact.genSnapshotIos,
                ),
              ),
              throwsA(isA<ArtifactBuildException>()),
            );
          });
        });

        group('when build succeeds', () {
          test('returns outFile', () async {
            final outFile = await runWithOverrides(
              () => builder.buildElfAotSnapshot(
                appDillPath: '/app/dill/path',
                outFilePath: '/path/to/out',
                genSnapshotArtifact: ShorebirdArtifact.genSnapshotIos,
              ),
            );

            expect(outFile.path, '/path/to/out');
          });
        });
      });

      group('buildDartBytecodeSnapshot', () {
        for (final (targetOS, targetArch, hasRegistrant) in [
          ('ios', 'arm64', false),
          ('ios', 'arm64', true),
          ('macos', 'arm64', false),
          ('macos', 'arm64', true),
          ('macos', 'x64', false),
          ('macos', 'x64', true),
        ]) {
          test(
            '$targetOS/$targetArch full profile generates portable registrant inputs: '
            '$hasRegistrant',
            () async {
              final packages =
                  File(
                      p.join(
                        projectRoot.path,
                        '.dart_tool',
                        'package_config.json',
                      ),
                    )
                    ..createSync(recursive: true)
                    ..writeAsStringSync(
                      jsonEncode({
                        'configVersion': 2,
                        'packages': [
                          {
                            'name': 'app',
                            'rootUri': '../',
                            'packageUri': 'lib/',
                          },
                        ],
                      }),
                    );
              final main = File(p.join(projectRoot.path, 'lib', 'main.dart'))
                ..createSync(recursive: true)
                ..writeAsStringSync('void main() {}');
              final registrant =
                  File(
                      p.join(
                        projectRoot.path,
                        '.dart_tool',
                        'flutter_build',
                        'dart_plugin_registrant.dart',
                      ),
                    )
                    ..createSync(recursive: true)
                    ..writeAsStringSync('// stale');
              when(
                () => shorebirdProcess.stream(
                  'flutter',
                  any(),
                  workingDirectory: projectRoot.path,
                  runInShell: false,
                ),
              ).thenAnswer((invocation) async {
                final args = invocation.positionalArguments[1] as List<String>;
                if (args.contains('gen_dart_plugin_registrant')) {
                  if (hasRegistrant) {
                    registrant.writeAsStringSync('void register() {}');
                  } else {
                    registrant.deleteSync();
                  }
                }
                return 0;
              });
              final host = 'a' * 64;
              await runWithOverrides(
                () => builder.buildDartBytecodeSnapshot(
                  inputFilePath: main.path,
                  outFilePath: '/out/base.sbr',
                  packageConfigPath: packages.path,
                  fullReplacement: true,
                  hostAbi: host,
                  targetOS: targetOS,
                  targetArch: targetArch,
                ),
              );
              final args =
                  verify(
                        () => shorebirdProcess.stream(
                          'dartaotruntime',
                          captureAny(),
                          runInShell: false,
                        ),
                      ).captured.single
                      as List<String>;
              expect(
                args,
                containsAll([
                  '--shorebird-full-replacement',
                  '--target-os=$targetOS',
                  '--shorebird-host-abi=$host',
                  '--filesystem-root=${projectRoot.path}',
                  '--filesystem-scheme=org-dartlang-root',
                  '--packages=org-dartlang-root:///.dart_tool/package_config.json',
                ]),
              );
              expect(args.last, 'package:app/main.dart');
              const uri =
                  'org-dartlang-root:///.dart_tool/flutter_build/dart_plugin_registrant.dart';
              expect(args.contains('--source=$uri'), hasRegistrant);
              expect(
                args.contains('-Dflutter.dart_plugin_registrant=$uri'),
                hasRegistrant,
              );
              expect(
                args.contains(
                  '--source=package:flutter/src/dart_plugin_registrant.dart',
                ),
                hasRegistrant,
              );
              expect(args, isNot(contains('--shorebird-structural-patching')));
              final flutterCalls = verify(
                () => shorebirdProcess.stream(
                  'flutter',
                  captureAny(),
                  workingDirectory: projectRoot.path,
                  runInShell: false,
                ),
              ).captured.cast<List<String>>();
              final registrantArgs = flutterCalls.singleWhere(
                (args) => args.first == 'assemble',
              );
              expect(
                registrantArgs,
                contains(
                  '-dTargetPlatform=${targetOS == 'macos' ? 'darwin' : 'ios'}',
                ),
              );
              if (targetOS == 'macos') {
                expect(
                  registrantArgs,
                  contains(
                    '-dDarwinArchs=${targetArch == 'x64' ? 'x86_64' : 'arm64'}',
                  ),
                );
              }
            },
          );
        }

        setUp(() {
          when(
            () => shorebirdProcess.stream(
              'flutter',
              ['pub', 'get'],
              workingDirectory: any(named: 'workingDirectory'),
              runInShell: false,
            ),
          ).thenAnswer((_) async => ExitCode.success.code);

          when(
            () => shorebirdArtifacts.getArtifactPath(
              artifact: ShorebirdArtifact.dartAotRuntime,
            ),
          ).thenReturn('dartaotruntime');
          when(
            () => shorebirdArtifacts.getArtifactPath(
              artifact: ShorebirdArtifact.dart2BytecodeSnapshot,
            ),
          ).thenReturn('dart2bytecode.dart.snapshot');
          when(
            () => shorebirdArtifacts.getArtifactPath(
              artifact: ShorebirdArtifact.flutterProductPlatformDill,
            ),
          ).thenReturn('platform_strong.dill');
        });

        for (final baseline in <String?>[null, '/release/baseline.bytecode']) {
          test('passes structural flag for baseline=$baseline', () async {
            await runWithOverrides(
              () => builder.buildDartBytecodeSnapshot(
                inputFilePath: '/app/lib/main.dart',
                outFilePath: '/out/patch.bytecode',
                patchBasePath: baseline,
                structuralUpdates: true,
              ),
            );
            verify(
              () => shorebirdProcess.stream(
                'dartaotruntime',
                any(
                  that: allOf([
                    contains('--shorebird-structural-patching'),
                    if (baseline != null) contains('--patch-base=$baseline'),
                  ]),
                ),
                runInShell: false,
              ),
            ).called(1);
          });
        }

        test('invokes dart2bytecode with release Flutter arguments', () async {
          final outFile = await runWithOverrides(
            () => builder.buildDartBytecodeSnapshot(
              inputFilePath: '/app/lib/main.dart',
              outFilePath: '/path/to/out.bytecode',
              packageConfigPath: '/app/.dart_tool/package_config.json',
              dartDefines: ['FOO=bar'],
              experiments: ['records'],
            ),
          );

          expect(outFile.path, '/path/to/out.bytecode');
          verify(
            () => shorebirdProcess.stream(
              'dartaotruntime',
              [
                'dart2bytecode.dart.snapshot',
                '--platform=platform_strong.dill',
                '--target=flutter',
                '--packages=/app/.dart_tool/package_config.json',
                '-DFOO=bar',
                '-Ddart.vm.profile=false',
                '-Ddart.vm.product=true',
                '--enable-experiment=records',
                '-o',
                '/path/to/out.bytecode',
                '/app/lib/main.dart',
              ],
              runInShell: false,
            ),
          ).called(1);
        });

        test('passes --bytecode-profile only for a diversified build '
            '(contract v3)', () async {
          final profile = BytecodeProfile(
            path: '/profiles/diversification-profile.json',
            id: 'sha256:${'0' * 64}',
          );
          builder.bytecodeProfile = profile;
          await runWithOverrides(
            () => builder.buildDartBytecodeSnapshot(
              inputFilePath: '/app/lib/main.dart',
              outFilePath: '/path/to/out.bytecode',
              patchBasePath: '/release/baseline.bytecode',
            ),
          );
          verify(
            () => shorebirdProcess.stream(
              'dartaotruntime',
              [
                'dart2bytecode.dart.snapshot',
                '--platform=platform_strong.dill',
                '--target=flutter',
                '--bytecode-profile=/profiles/diversification-profile.json',
                '--patch-base=/release/baseline.bytecode',
                '-Ddart.vm.profile=false',
                '-Ddart.vm.product=true',
                '-o',
                '/path/to/out.bytecode',
                '/app/lib/main.dart',
              ],
              runInShell: false,
            ),
          ).called(1);
        });

        test(
          'restores pinned packages before compiling a baseline delta',
          () async {
            await runWithOverrides(
              () => builder.buildDartBytecodeSnapshot(
                inputFilePath: '/app/lib/main.dart',
                outFilePath: '/out/delta.bytecode',
                packageConfigPath: '/app/.dart_tool/package_config.json',
                patchBasePath: '/release/baseline.bytecode',
              ),
            );
            verifyInOrder([
              () => shorebirdProcess.stream(
                'flutter',
                ['pub', 'get'],
                workingDirectory: '/app',
                runInShell: false,
              ),
              () => shorebirdProcess.stream(
                'dartaotruntime',
                any(that: contains('--patch-base=/release/baseline.bytecode')),
                runInShell: false,
              ),
            ]);
          },
        );

        test('omits package config when none is provided', () async {
          await runWithOverrides(
            () => builder.buildDartBytecodeSnapshot(
              inputFilePath: '/app/lib/main.dart',
              outFilePath: '/path/to/out.bytecode',
            ),
          );

          final captured =
              verify(
                    () => shorebirdProcess.stream(
                      'dartaotruntime',
                      captureAny(),
                      runInShell: false,
                    ),
                  ).captured.single
                  as List<String>;
          expect(
            captured,
            isNot(contains('--packages=/app/.dart_tool/package_config.json')),
          );
        });

        group('when build fails', () {
          setUp(() {
            when(
              () => shorebirdProcess.stream(
                any(),
                any(),
                runInShell: any(named: 'runInShell'),
              ),
            ).thenAnswer((_) async => ExitCode.software.code);
          });

          test('throws ArtifactBuildException', () {
            expect(
              () => runWithOverrides(
                () => builder.buildDartBytecodeSnapshot(
                  inputFilePath: '/app/lib/main.dart',
                  outFilePath: '/path/to/out.bytecode',
                ),
              ),
              throwsA(isA<ArtifactBuildException>()),
            );
          });
        });
      });
    });

    group('buildWindowsApp', () {
      late Directory windowsReleaseDirectory;

      setUp(() {
        windowsReleaseDirectory = Directory(
          p.join(
            projectRoot.path,
            'build',
            'windows',
            'x64',
            'runner',
            'Release',
          ),
        );
        when(
          () => artifactManager.getWindowsReleaseDirectory(),
        ).thenReturn(windowsReleaseDirectory);
        when(
          () => shorebirdProcess.stream(
            'flutter',
            [
              'build',
              'windows',
              '--release',
            ],
            runInShell: false,
            onStart: any(named: 'onStart'),
          ),
        ).thenAnswer((_) async => ExitCode.success.code);
      });

      test(
        'skips --shorebird-trace when help probe shows no support',
        () async {
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => Version(3, 41, 7));
          when(
            () => shorebirdProcess.run(
              'flutter',
              ['build', 'windows', '-h', '-v'],
              runInShell: false,
            ),
          ).thenAnswer(
            (_) async => const ShorebirdProcessResult(
              exitCode: 0,
              stdout: 'no trace flag here',
              stderr: '',
            ),
          );

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'windows');
            await builder.buildWindowsApp();
          });

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'windows',
                '--release',
              ],
              environment: any(named: 'environment'),
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        },
      );

      group('when target is provided', () {
        test('forwards target to flutter command', () async {
          await runWithOverrides(
            () => builder.buildWindowsApp(target: 'target.dart'),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              [
                'build',
                'windows',
                '--release',
                '--target=target.dart',
              ],
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });

      group('when flutter build fails', () {
        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.software.code);
        });

        test('throws ArtifactBuildException', () async {
          expect(
            () => runWithOverrides(() => builder.buildWindowsApp()),
            throwsA(
              isA<ArtifactBuildException>()
                  .having(
                    (e) => e.message,
                    'message',
                    equals('''
Failed to build windows app.
Command: flutter build windows --release
Reason: Exited with code 70.'''),
                  )
                  .having(
                    (e) => e.fixRecommendation,
                    'recommendation',
                    startsWith(
                      ArtifactBuilder.runVanillaFlutterBuildRecommendation(
                        '',
                      ).substring(0, 80),
                    ),
                  ),
            ),
          );
        });
      });

      group('when flutter build succeeds', () {
        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('returns path to Release directory', () async {
          final result = await runWithOverrides(
            () => builder.buildWindowsApp(),
          );

          expect(
            result.path,
            endsWith(p.join('build', 'windows', 'x64', 'runner', 'Release')),
          );
        });
      });

      group('when public key is provided', () {
        const publicKey = 'publicKey';

        setUp(() {
          when(
            () => shorebirdProcess.stream(
              any(),
              any(),
              environment: any(named: 'environment'),
              runInShell: any(named: 'runInShell'),
              onStart: any(named: 'onStart'),
            ),
          ).thenAnswer((_) async => ExitCode.success.code);
        });

        test('provides public key as environment variable', () async {
          await runWithOverrides(
            () => builder.buildWindowsApp(base64PublicKey: publicKey),
          );

          verify(
            () => shorebirdProcess.stream(
              'flutter',
              ['build', 'windows', '--release'],
              environment: {'SHOREBIRD_PUBLIC_KEY': publicKey},
              runInShell: false,
              onStart: any(named: 'onStart'),
            ),
          ).called(1);
        });
      });
    });

    group('verifyHardenedArtifact (P6)', () {
      const hardenedEnvironment = {
        'SHOREBIRD_SECURITY_PROFILE': 'hardened',
        'SHOREBIRD_TOOLCHAIN_ID': 'sha256:1111',
      };

      void stub(ShorebirdProcessResult result) => when(
        () => shorebirdProcess.run(
          'flutter',
          any(),
          environment: any(named: 'environment'),
          runInShell: false,
        ),
      ).thenAnswer((_) async => result);

      test('runs the hidden verifier with the hardened build environment and '
          'returns its report', () async {
        stub(
          const ShorebirdProcessResult(
            exitCode: 0,
            stdout:
                'note\n'
                '{"verified":true,"content_verified":true,"stage":"build",'
                '"distribution_verified":false,"manifests":[],"modules":[]}\n',
            stderr: '',
          ),
        );
        builder.securityBuildEnvironment = hardenedEnvironment;
        final report = await runWithOverrides(
          () => builder.verifyHardenedArtifact(
            artifactPath: '/out/app.aab',
            platform: 'android',
            recordManifests: ['a' * 64],
          ),
        );
        expect(report['verified'], isTrue);
        verify(
          () => shorebirdProcess.run(
            'flutter',
            [
              '--no-version-check',
              'shorebird-verify-artifact',
              '--artifact=/out/app.aab',
              '--platform=android',
              '--stage=build',
              '--record-manifest=${'a' * 64}',
            ],
            environment: hardenedEnvironment,
            runInShell: false,
          ),
        ).called(1);
      });

      test('a refused, silent or unverified report fails the build', () async {
        builder.securityBuildEnvironment = hardenedEnvironment;
        for (final result in [
          const ShorebirdProcessResult(
            exitCode: 1,
            stdout: '',
            stderr: 'module_mismatch: the packaged engine',
          ),
          const ShorebirdProcessResult(
            exitCode: 0,
            stdout: 'garbage',
            stderr: '',
          ),
          const ShorebirdProcessResult(
            exitCode: 0,
            stdout: '{"verified":false}',
            stderr: '',
          ),
        ]) {
          stub(result);
          await expectLater(
            runWithOverrides(
              () => builder.verifyHardenedArtifact(
                artifactPath: '/out/app.aab',
                platform: 'android',
              ),
            ),
            throwsA(isA<ArtifactBuildException>()),
            reason: '${result.stdout} ${result.stderr}',
          );
        }
      });
    });

    group('prepareBuildTrace', () {
      test(
        'leaves traceFile null when Flutter pin does not support tracing',
        () async {
          // shorebirdFlutter.resolveFlutterVersion default in setUp is 3.0.0,
          // which is below buildTraceSupportConstraint.minVersion.
          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'android');
            expect(buildTraceSession.traceFile, isNull);
            expect(buildTraceSession.platform, 'android');
          });
        },
      );

      test('sets traceFile for a version at the floor', () async {
        when(
          () => shorebirdFlutter.resolveFlutterVersion(any()),
        ).thenAnswer((_) async => buildTraceSupportConstraint.minVersion);

        await runWithOverrides(() async {
          await builder.prepareBuildTrace(platform: 'android');
          expect(buildTraceSession.traceFile, isNotNull);
        });
      });

      test(
        'treats unresolved Flutter version as new enough (dev pin)',
        () async {
          // resolveFlutterVersion returns null for revisions not on a
          // flutter_release branch (e.g. a pinned dev revision). The
          // minVersion fallback admits these.
          when(
            () => shorebirdFlutter.resolveFlutterVersion(any()),
          ).thenAnswer((_) async => null);

          await runWithOverrides(() async {
            await builder.prepareBuildTrace(platform: 'android');
            expect(buildTraceSession.traceFile, isNotNull);
          });
        },
      );
    });

    group('writeBuildTraceSummary', () {
      test('logs detail and returns when trace file is missing', () async {
        when(
          () => shorebirdFlutter.resolveFlutterVersion(any()),
        ).thenAnswer((_) async => Version(3, 41, 7));

        await runWithOverrides(() async {
          await builder.prepareBuildTrace(platform: 'android');
          // Simulate a build that never produced a trace file (e.g. an
          // older Flutter that accepts --shorebird-trace but silently
          // drops the flag, or a build that failed before writing).
          expect(buildTraceSession.traceFile!.existsSync(), isFalse);
          builder.writeBuildTraceSummary();
          expect(buildTraceSession.summary, isNull);
        });

        verify(
          () => logger.detail(
            any(that: contains('Skipping build trace summary')),
          ),
        ).called(1);
      });
    });
  });
}
