import 'dart:io';

import 'package:args/args.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/command_error.dart';
import 'package:shorebird_cli/src/commands/patch/macos_patcher.dart';
import 'package:shorebird_cli/src/commands/release/macos_releaser.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/doctor.dart';
import 'package:shorebird_cli/src/flutter_version_constraints.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/apple/plist.dart';
import 'package:shorebird_cli/src/platform/platform.dart' show Arch;
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_validator.dart';
import 'package:shorebird_cli/src/validators/validators.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';

void main() {
  useTempWorkingDirectory();
  group(MacosEntitlementsValidator, () {
    const forbidden = [
      'com.apple.security.cs.allow-jit',
      'com.apple.security.cs.allow-unsigned-executable-memory',
      'com.apple.security.cs.disable-executable-page-protection',
      'com.apple.security.cs.disable-library-validation',
      'com.apple.security.cs.allow-dyld-environment-variables',
      'com.apple.security.cs.debugger',
      'com.apple.security.get-task-allow',
      'get-task-allow',
    ];
    const interpreterPolicy = ShorebirdYaml(
      appId: 'app',
      aotPatchRuntimeMode: 'dart-bytecode-interpreter',
      aotPatchFullReplacement: true,
    );
    const entitlementsPlistWithoutEntitlements = '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
</dict>
</plist>
''';

    const entitlementsPlistWithAllEntitlements = '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.cs.allow-unsigned-executable-memory</key>
	<true/>
	<key>com.apple.security.network.client</key>
	<true/>
</dict>
</plist>
''';

    const entitlementsPlistWithNetworkOnly = '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.network.client</key>
	<true/>
</dict>
</plist>
''';

    late Directory projectRoot;
    late NativePlatform platform;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late MacosEntitlementsValidator validator;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          platformRef.overrideWith(() => platform),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
        },
      );
    }

    File releaseEntitlementsFile() => File(
      p.join(projectRoot.path, 'macos', 'Runner', 'Release.entitlements'),
    );

    void setUpProjectRoot({String? entitlements}) {
      Directory(
        p.join(projectRoot.path, 'macos', 'Runner'),
      ).createSync(recursive: true);

      if (entitlements != null) {
        releaseEntitlementsFile()
          ..createSync(recursive: true)
          ..writeAsStringSync(entitlements);
      }
    }

    const sandboxKey = MacosEntitlementsValidator.appSandboxKey;
    const networkKey = MacosEntitlementsValidator.networkClientEntitlementKey;
    void writeEntitlements(
      Map<String, Object> values, {
      Object? sandbox = true,
    }) {
      setUpProjectRoot(entitlements: entitlementsPlistWithoutEntitlements);
      final plist = Plist(file: releaseEntitlementsFile());
      if (sandbox == null) {
        plist.properties.remove(sandboxKey);
      } else {
        plist.properties[sandboxKey] = sandbox;
      }
      plist.properties.addAll(values);
      releaseEntitlementsFile().writeAsStringSync(plist.toString());
    }

    setUp(() {
      projectRoot = Directory.systemTemp.createTempSync();
      final ownedProjectRoot = projectRoot;
      addTearDown(() => ownedProjectRoot.deleteSync(recursive: true));
      platform = TestNativePlatform(
        operatingSystem: NativePlatform.macOS,
        environment: {},
      );
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();

      when(() => shorebirdEnv.getFlutterProjectRoot()).thenReturn(projectRoot);
      when(() => shorebirdEnv.flutterRevision).thenReturn('deadbeef');
      when(() => shorebirdEnv.getPubspecYaml()).thenReturn(null);
      when(
        () => shorebirdFlutter.getVersion(),
      ).thenAnswer((_) async => Version(3, 50, 0));
      when(() => shorebirdFlutter.getConfig()).thenReturn({});

      validator = MacosEntitlementsValidator();
    });

    group('App Sandbox', () {
      for (final sandbox in [null, false]) {
        test('sandbox=$sandbox needs only the native memory fix', () async {
          writeEntitlements({}, sandbox: sandbox);
          final issues = await runWithOverrides(validator.validate);
          expect(
            issues.single.message,
            contains('Allow Unsigned Executable Memory'),
          );
          await runWithOverrides(issues.single.fix!);
          final properties = Plist(file: releaseEntitlementsFile()).properties;
          expect(properties[sandboxKey], sandbox);
          expect(properties, isNot(contains(networkKey)));
          await runWithOverrides(MacosEntitlementsValidator.assertBeforeBuild);
        });
      }

      test('rejects non-Boolean sandbox values without a fix', () async {
        validator = MacosEntitlementsValidator(checkExecutableMemory: false);
        for (final value in ['true', 'false', 0, 1]) {
          writeEntitlements({networkKey: true}, sandbox: value);
          final issues = await runWithOverrides(validator.validate);
          expect(issues.single.severity, ValidationIssueSeverity.error);
          expect(issues.single.message, contains(sandboxKey));
          expect(issues.single.fix, isNull);
        }
      });

      test(
        'requires Boolean true for sandboxed outgoing connections',
        () async {
          for (final value in [false, 'true', 1]) {
            writeEntitlements({networkKey: value});
            await expectLater(
              runWithOverrides(MacosEntitlementsValidator.assertBeforeBuild),
              throwsA(
                isA<CommandError>().having(
                  (error) => error.hint,
                  'hint',
                  contains('Outgoing Connections'),
                ),
              ),
            );
          }
        },
      );
    });

    group('data-only interpreter policy', () {
      setUp(() {
        when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(interpreterPolicy);
      });

      test(
        'requires network only and never offers an executable-memory fix',
        () async {
          writeEntitlements({});
          final issues = await runWithOverrides(validator.validate);
          expect(issues, hasLength(1));
          expect(issues.single.message, contains('Outgoing Connections'));
          await runWithOverrides(issues.single.fix!);
          final properties = Plist(file: releaseEntitlementsFile()).properties;
          expect(
            properties[MacosEntitlementsValidator.networkClientEntitlementKey],
            isTrue,
          );
          for (final key in forbidden) {
            expect(properties, isNot(contains(key)));
          }
          expect(await runWithOverrides(validator.validate), isEmpty);
        },
      );

      test(
        'absent and Boolean false grants are disabled; other types fail closed',
        () async {
          writeEntitlements({
            MacosEntitlementsValidator.networkClientEntitlementKey: true,
            for (final key in forbidden) key: false,
          });
          expect(await runWithOverrides(validator.validate), isEmpty);
          for (final value in [true, 'true', 'false', 0, 1]) {
            for (final key in forbidden) {
              writeEntitlements({
                MacosEntitlementsValidator.networkClientEntitlementKey: true,
                key: value,
              });
              final issues = await runWithOverrides(validator.validate);
              expect(issues, hasLength(1), reason: '$key=$value');
              expect(issues.single.severity, ValidationIssueSeverity.error);
              expect(issues.single.message, contains(key));
              expect(issues.single.fix, isNull);
            }
          }
        },
      );

      test(
        'incomplete interpreter configuration cannot receive native fixes',
        () async {
          when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
            const ShorebirdYaml(
              appId: 'app',
              aotPatchRuntimeMode: 'dart-bytecode-interpreter',
            ),
          );
          writeEntitlements({
            MacosEntitlementsValidator.networkClientEntitlementKey: true,
          });
          expect(await runWithOverrides(validator.validate), isEmpty);
        },
      );
    });

    test('native policy and executable-memory fix remain unchanged', () async {
      when(() => shorebirdEnv.getShorebirdYaml()).thenReturn(
        const ShorebirdYaml(
          appId: 'app',
          aotPatchRuntimeMode: 'native-aot',
        ),
      );
      writeEntitlements({
        MacosEntitlementsValidator.networkClientEntitlementKey: true,
      });
      final issues = await runWithOverrides(validator.validate);
      expect(issues, hasLength(1));
      expect(
        issues.single.message,
        contains('Allow Unsigned Executable Memory'),
      );
      await runWithOverrides(issues.single.fix!);
      expect(await runWithOverrides(validator.validate), isEmpty);
    });

    test(
      'a stale native doctor fix cannot enable memory after YAML mode changes',
      () async {
        writeEntitlements({
          MacosEntitlementsValidator.networkClientEntitlementKey: true,
        });
        final nativeIssues = await runWithOverrides(validator.validate);
        expect(nativeIssues, hasLength(1));
        when(
          () => shorebirdEnv.getShorebirdYaml(),
        ).thenReturn(interpreterPolicy);
        expect(
          () => runWithOverrides(nativeIssues.single.fix!),
          throwsException,
        );
        expect(
          Plist(file: releaseEntitlementsFile()).properties,
          isNot(
            contains(
              MacosEntitlementsValidator.allowUnsignedExecutableMemoryKey,
            ),
          ),
        );
      },
    );

    test(
      'real YAML selects strict validators for release, patch and doctor fix',
      () async {
        // useTempWorkingDirectory supplies an isolate-local working directory.
        projectRoot = Directory.current;
        File('shorebird.yaml').writeAsStringSync('''
app_id: app
aot_patch_runtime_mode: dart-bytecode-interpreter
aot_patch_full_replacement: true
''');
        shorebirdEnv = ShorebirdEnv(
          flutterProjectRootOverride: projectRoot.path,
        );
        final actualDoctor = Doctor();
        final logger = MockShorebirdLogger();
        when(() => logger.progress(any())).thenReturn(MockProgress());
        final args = MockArgResults();
        final release = MacosReleaser(
          argResults: args,
          flavor: null,
          target: null,
        );
        final patch = MacosPatcher(
          argParser: ArgParser(),
          argResults: args,
          flavor: null,
          target: null,
        );
        await runScoped(
          () async {
            final selections = [
              release.applePlatformValidators,
              patch.applePlatformValidators,
              actualDoctor.initAndDoctorValidators
                  .whereType<MacosEntitlementsValidator>()
                  .toList(),
            ];
            const preflight = ShorebirdValidator();
            for (final selected in selections) {
              for (final sandbox in [null, false]) {
                writeEntitlements({}, sandbox: sandbox);
                await preflight.validatePreconditions(validators: selected);
                await actualDoctor.runValidators(selected, applyFixes: true);
                final properties = Plist(
                  file: releaseEntitlementsFile(),
                ).properties;
                expect(properties, {sandboxKey: ?sandbox});
                writeEntitlements({forbidden.first: true}, sandbox: sandbox);
                await expectLater(
                  preflight.validatePreconditions(validators: selected),
                  throwsA(isA<ValidationFailedException>()),
                );
              }
              writeEntitlements({
                MacosEntitlementsValidator.networkClientEntitlementKey: true,
              });
              await preflight.validatePreconditions(
                validators: selected,
              );
              writeEntitlements({
                MacosEntitlementsValidator.networkClientEntitlementKey: true,
                MacosEntitlementsValidator.allowUnsignedExecutableMemoryKey:
                    true,
              });
              await expectLater(
                preflight.validatePreconditions(
                  validators: selected,
                ),
                throwsA(isA<ValidationFailedException>()),
              );
              writeEntitlements({});
              await actualDoctor.runValidators(selected, applyFixes: true);
              final properties = Plist(
                file: releaseEntitlementsFile(),
              ).properties;
              expect(
                properties[MacosEntitlementsValidator
                    .networkClientEntitlementKey],
                isTrue,
              );
              for (final key in forbidden) {
                expect(properties, isNot(contains(key)));
              }
              expect((await actualDoctor.validate(selected)).single.ok, isTrue);
            }
          },
          values: {
            shorebirdEnvRef.overrideWith(() => shorebirdEnv),
            doctorRef.overrideWith(() => actualDoctor),
            loggerRef.overrideWith(() => logger),
          },
        );
      },
    );

    group('description', () {
      test('returns the correct description', () {
        expect(
          runWithOverrides(() => validator.description),
          'macOS app has correct entitlements',
        );
      });
    });

    group('canRunInCurrentContext', () {
      group('when macos directory exists', () {
        setUp(setUpProjectRoot);

        test('returns true', () {
          expect(
            runWithOverrides(() => validator.canRunInCurrentContext()),
            isTrue,
          );
        });
      });

      group('when macos directory does not exist', () {
        test('returns false', () {
          expect(
            runWithOverrides(() => validator.canRunInCurrentContext()),
            isFalse,
          );
          expect(
            runWithOverrides(() => validator.incorrectContextMessage),
            contains(
              '''The command you are running must be run within a Flutter app project that supports the macOS platform.''',
            ),
          );
        });
      });
    });

    group('validate', () {
      group('when release entitlements plist does not exist', () {
        setUp(setUpProjectRoot);

        test('returns a validation issue with no fix', () async {
          final issues = await runWithOverrides(() => validator.validate());
          expect(issues, hasLength(1));
          expect(
            issues[0],
            equals(
              const ValidationIssue(
                severity: ValidationIssueSeverity.error,
                message: 'Unable to find a Release.entitlements file',
              ),
            ),
          );
        });
      });

      group('when release entitlements plist exists', () {
        group('when entitlements are missing', () {
          setUp(() {
            setUpProjectRoot(
              entitlements: entitlementsPlistWithoutEntitlements,
            );
          });

          test('returns validation issues with fixes', () async {
            final validationResults = await runWithOverrides(
              () => validator.validate(),
            );
            expect(validationResults, hasLength(2));
            final networkIssue = validationResults[0];
            expect(networkIssue.severity, ValidationIssueSeverity.error);
            expect(
              networkIssue.message,
              contains(
                '''is missing the Outgoing Connections (com.apple.security.network.client) entitlement.''',
              ),
            );
            expect(networkIssue.fix, isNotNull);
            expect(
              MacosEntitlementsValidator.hasEntitlement(
                plistFile: releaseEntitlementsFile(),
                key: MacosEntitlementsValidator.networkClientEntitlementKey,
              ),
              isFalse,
            );
            await runWithOverrides(() => networkIssue.fix!());
            expect(
              MacosEntitlementsValidator.hasEntitlement(
                plistFile: releaseEntitlementsFile(),
                key: MacosEntitlementsValidator.networkClientEntitlementKey,
              ),
              isTrue,
            );

            final unsignedMemoryIssue = validationResults[1];
            expect(unsignedMemoryIssue.severity, ValidationIssueSeverity.error);
            expect(
              unsignedMemoryIssue.message,
              contains(
                '''is missing the Allow Unsigned Executable Memory (com.apple.security.cs.allow-unsigned-executable-memory) entitlement.''',
              ),
            );
            expect(unsignedMemoryIssue.fix, isNotNull);
            expect(
              MacosEntitlementsValidator.hasEntitlement(
                plistFile: releaseEntitlementsFile(),
                key:
                    MacosEntitlementsValidator.allowUnsignedExecutableMemoryKey,
              ),
              isFalse,
            );
            await runWithOverrides(() => unsignedMemoryIssue.fix!());
            expect(
              MacosEntitlementsValidator.hasEntitlement(
                plistFile: releaseEntitlementsFile(),
                key:
                    MacosEntitlementsValidator.allowUnsignedExecutableMemoryKey,
              ),
              isTrue,
            );
          });
        });

        group('when only the network entitlement is present', () {
          setUp(() {
            setUpProjectRoot(entitlements: entitlementsPlistWithNetworkOnly);
          });

          List<String> missingKeys(List<ValidationIssue> issues) => [
            for (final issue in issues) issue.message,
          ];

          Future<List<ValidationIssue>> validate() =>
              runWithOverrides(() => validator.validate());

          void expectExecutableMemoryRequired(List<ValidationIssue> issues) {
            expect(issues, hasLength(1));
            expect(
              missingKeys(issues).single,
              contains(
                MacosEntitlementsValidator.allowUnsignedExecutableMemoryKey,
              ),
            );
          }

          test('requires it before Flutter 3.50.1, even arm64 only', () async {
            platform = TestNativePlatform(
              operatingSystem: NativePlatform.macOS,
              environment: {'FLUTTER_MACOS_ARM64_ONLY': 'true'},
            );
            expectExecutableMemoryRequired(await validate());
          });

          test('does not read flutter config before 3.50.1', () async {
            expectExecutableMemoryRequired(await validate());
            verifyNever(() => shorebirdFlutter.getConfig());
          });

          test('requires it on the first cut of 3.50.1, even arm64 '
              'only', () async {
            when(
              () => shorebirdFlutter.getVersion(),
            ).thenAnswer((_) async => Version(3, 50, 1));
            when(
              () => shorebirdEnv.flutterRevision,
            ).thenReturn(macosArm64InterpreterFirst3501Revision);
            when(
              () => shorebirdFlutter.getConfig(),
            ).thenReturn({'enable-macos-arm64-only': 'true'});
            expectExecutableMemoryRequired(await validate());
          });

          test('allows leaving it out on a later cut of 3.50.1, arm64 '
              'only', () async {
            when(
              () => shorebirdFlutter.getVersion(),
            ).thenAnswer((_) async => Version(3, 50, 1));
            when(
              () => shorebirdFlutter.getConfig(),
            ).thenReturn({'enable-macos-arm64-only': 'true'});
            expect(await validate(), isEmpty);
          });

          group('when the Flutter version is unknown', () {
            setUp(() {
              when(
                () => shorebirdFlutter.getVersion(),
              ).thenAnswer((_) async => null);
            });

            test('requires it for a universal build', () async {
              expectExecutableMemoryRequired(await validate());
            });

            test('leaves an arm64-only build to the post-build '
                'check', () async {
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': 'true'});
              expect(await validate(), isEmpty);
            });
          });

          test('is not checked when checkExecutableMemory is false', () async {
            validator = MacosEntitlementsValidator(
              checkExecutableMemory: false,
            );
            expect(await validate(), isEmpty);
            verifyNever(() => shorebirdFlutter.getVersion());
          });

          group('on Flutter 3.50.2', () {
            setUp(() {
              when(
                () => shorebirdFlutter.getVersion(),
              ).thenAnswer((_) async => Version(3, 50, 2));
            });

            test('requires it for a universal build', () async {
              expectExecutableMemoryRequired(await validate());
            });

            test('allows leaving it out with flutter config '
                '--enable-macos-arm64-only', () async {
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': 'true'});
              expect(await validate(), isEmpty);
            });

            test(
              'allows leaving it out with FLUTTER_MACOS_ARM64_ONLY',
              () async {
                platform = TestNativePlatform(
                  operatingSystem: NativePlatform.macOS,
                  environment: {'FLUTTER_MACOS_ARM64_ONLY': 'TRUE'},
                );
                expect(await validate(), isEmpty);
              },
            );

            test('flutter config --no-enable-macos-arm64-only overrides '
                'FLUTTER_MACOS_ARM64_ONLY', () async {
              platform = TestNativePlatform(
                operatingSystem: NativePlatform.macOS,
                environment: {'FLUTTER_MACOS_ARM64_ONLY': 'true'},
              );
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': 'false'});
              expectExecutableMemoryRequired(await validate());
            });

            test('pubspec.yaml false overrides flutter config and the '
                'environment', () async {
              platform = TestNativePlatform(
                operatingSystem: NativePlatform.macOS,
                environment: {'FLUTTER_MACOS_ARM64_ONLY': 'true'},
              );
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': 'true'});
              when(() => shorebirdEnv.getPubspecYaml()).thenReturn(
                Pubspec.parse('''
name: app
flutter:
  config:
    enable-macos-arm64-only: false
'''),
              );
              expectExecutableMemoryRequired(await validate());
            });

            test('a non-bool pubspec.yaml value falls through to flutter '
                'config', () async {
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': 'true'});
              when(() => shorebirdEnv.getPubspecYaml()).thenReturn(
                Pubspec.parse('''
name: app
flutter:
  config:
    enable-macos-arm64-only: yes please
'''),
              );
              expect(await validate(), isEmpty);
            });

            test('an unset flutter config falls through to the '
                'environment', () async {
              platform = TestNativePlatform(
                operatingSystem: NativePlatform.macOS,
                environment: {'FLUTTER_MACOS_ARM64_ONLY': 'true'},
              );
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': '(Not set)'});
              expect(await validate(), isEmpty);
            });

            test('the pubspec.yaml setting overrides flutter config', () async {
              when(
                () => shorebirdFlutter.getConfig(),
              ).thenReturn({'enable-macos-arm64-only': 'false'});
              when(() => shorebirdEnv.getPubspecYaml()).thenReturn(
                Pubspec.parse('''
name: app
flutter:
  config:
    enable-macos-arm64-only: true
'''),
              );
              expect(await validate(), isEmpty);
              verifyNever(() => shorebirdFlutter.getConfig());
            });
          });
        });

        group('when entitlements are present', () {
          setUp(() {
            setUpProjectRoot(
              entitlements: entitlementsPlistWithAllEntitlements,
            );
          });

          test('returns an empty list', () async {
            expect(await runWithOverrides(() => validator.validate()), isEmpty);
          });

          test('does not look up the Flutter version', () async {
            await runWithOverrides(() => validator.validate());
            verifyNever(() => shorebirdFlutter.getVersion());
          });

          test('assertBuiltAppCanLoadPatches accepts any build', () {
            expect(
              () => runWithOverrides(
                () => MacosEntitlementsValidator.assertBuiltAppCanLoadPatches(
                  architectures: {Arch.arm64, Arch.x86_64},
                ),
              ),
              returnsNormally,
            );
          });
        });
      });
    });
  });
}
