import 'dart:convert';
import 'dart:io';

import 'package:checked_yaml/checked_yaml.dart';
import 'package:crypto/crypto.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart' show NativePlatform, TestNativePlatform;
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_apple_boot_mount.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/user_config.dart';
import 'package:test/test.dart';

import 'helpers.dart';
import 'mocks.dart';

/// An explicitly configured development environment; the CLI names none.
const devHostedUrl = 'https://api-dev.operator.example';
const devAuthServiceUrl = 'https://auth-dev.operator.example';
const devConsoleUrl = 'https://console-dev.operator.example';
const devVariables = {
  'SHOREBIRD_DEV_HOSTED_URL': devHostedUrl,
  'SHOREBIRD_DEV_AUTH_SERVICE_URL': devAuthServiceUrl,
  'SHOREBIRD_DEV_CONSOLE_URL': devConsoleUrl,
};
const configuredDevEnvironment = (
  hostedUrl: devHostedUrl,
  authServiceUrl: devAuthServiceUrl,
  consoleUrl: devConsoleUrl,
);

void main() {
  useTempWorkingDirectory();
  final certificate = File(
    packagePath(
      'test/src/selection_v3/fixtures/first-party-tls/ca-values/valid-root.txt',
    ),
  ).readAsStringSync();
  group(CacheCorruptedException, () {
    test('defaults to advising a full cache wipe', () {
      const exception = CacheCorruptedException('Could not read a file.');

      expect(
        exception.toString(),
        'Could not read a file. Your Shorebird installation may be corrupted. '
        "Try running 'shorebird cache clean' and retrying.",
      );
    });

    test('uses a caller-supplied remedy in place of the wipe', () {
      const exception = CacheCorruptedException(
        'Could not move /cache/abc123 aside.',
        remedy: 'Remove /cache/abc123 and run this command again.',
      );

      // Wiping the cache takes every other installed revision with it, so a
      // caller that knows the smaller repair has to be able to say so.
      expect(
        exception.toString(),
        'Could not move /cache/abc123 aside. '
        'Remove /cache/abc123 and run this command again.',
      );
      expect(exception.toString(), isNot(contains('shorebird cache clean')));
    });
  });

  group(ShorebirdEnv, () {
    const flutterRevision = 'test-flutter-revision';
    late TestNativePlatform platform;
    late Directory shorebirdRoot;
    late Uri platformScript;
    late UserConfig userConfig;
    late ShorebirdEnv shorebirdEnv;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        () => body(),
        values: {
          platformRef.overrideWith(() => platform),
          isJsonModeRef.overrideWith(() => false),
          userConfigRef.overrideWith(() => userConfig),
        },
      );
    }

    setUp(() {
      shorebirdRoot = Directory.systemTemp.createTempSync();
      platformScript = Uri.file(
        p.join(shorebirdRoot.path, 'bin', 'cache', 'shorebird.snapshot'),
      );
      File(p.join(shorebirdRoot.path, 'bin', 'internal', 'flutter.version'))
        ..createSync(recursive: true)
        ..writeAsStringSync(flutterRevision, flush: true);
      platform = TestNativePlatform(environment: {}, script: platformScript);
      userConfig = UserConfig(
        file: File(p.join(shorebirdRoot.path, 'config.json')),
      );
      shorebirdEnv = runWithOverrides(ShorebirdEnv.new);
    });

    group('copyWith', () {
      test('creates a new instance with the provided values', () {
        final newEnv = runWithOverrides(
          () => shorebirdEnv.copyWith(flutterRevisionOverride: 'test'),
        );
        expect(newEnv, isNot(same(shorebirdEnv)));
        expect(newEnv.flutterRevision, equals('test'));
      });

      test('uses existing values when not provided', () {
        final newEnv = runWithOverrides(() => shorebirdEnv.copyWith());
        expect(newEnv, isNot(same(shorebirdEnv)));
        expect(
          runWithOverrides(() => newEnv.flutterRevision),
          equals(flutterRevision),
        );
      });

      test('preserves flutterProjectRootOverride', () {
        final tempDir = Directory.systemTemp.createTempSync();
        final env = ShorebirdEnv(flutterProjectRootOverride: tempDir.path);
        final copied = env.copyWith(flutterRevisionOverride: 'rev-2');
        expect(copied.flutterRevision, equals('rev-2'));
        expect(copied.getFlutterProjectRoot()?.path, equals(tempDir.path));
      });
    });

    group('configDirectory', () {
      late String home;

      setUp(() {
        home = Directory.systemTemp.createTempSync().path;
        platform = platform.copyWith(
          environment: {
            'HOME': home,
            'APPDATA': home,
            'XDG_CONFIG_HOME': p.join(home, '.config'),
          },
        );
      });

      test("is found from the scoped platform's environment", () {
        final path = runWithOverrides(() => shorebirdEnv.configDirectory.path);
        expect(path, endsWith(executableName));
        expect(p.isWithin(home, path), isTrue);
      });

      test('holds logsDirectory', () {
        final path = runWithOverrides(() => shorebirdEnv.logsDirectory.path);
        expect(path, endsWith(p.join(executableName, 'logs')));
        expect(p.isWithin(home, path), isTrue);
      });
    });

    group('shorebirdRoot', () {
      test('returns correct directory for legacy snapshot layout', () {
        expect(
          runWithOverrides(() => shorebirdEnv.shorebirdRoot.path),
          equals(shorebirdRoot.path),
        );
      });

      test('returns correct directory for compiled executable layout', () {
        platformScript = Uri.file(
          p.join(shorebirdRoot.path, 'bin', 'shorebird'),
        );
        platform = platform.copyWith(script: platformScript);

        expect(
          runWithOverrides(() => shorebirdEnv.shorebirdRoot.path),
          equals(shorebirdRoot.path),
        );
      });
    });

    group('getShorebirdYamlFile', () {
      test('returns correct file', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          runWithOverrides(
            () => shorebirdEnv.getShorebirdYamlFile(cwd: tempDir).path,
          ),
          equals(p.join(tempDir.path, 'shorebird.yaml')),
        );
      });
    });

    group('getFlutterProjectRoot', () {
      test('uses override when provided', () {
        final tempDir = Directory.systemTemp.createTempSync();
        final overridePubspec = File(
          p.join(tempDir.path, 'override', 'pubspec.yaml'),
        );
        final override = overridePubspec.parent.path;
        File(p.join(tempDir.path, 'pubspec.yaml')).createSync(recursive: true);
        expect(
          runWithOverrides(
            () => ShorebirdEnv(
              flutterProjectRootOverride: override,
            ).getFlutterProjectRoot(),
          ),
          isA<Directory>().having((d) => d.path, 'absolute', override),
        );
      });

      test('returns null when no Flutter project exists', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getFlutterProjectRoot()),
            getCurrentDirectory: () => tempDir,
          ),
          isNull,
        );
      });

      test('returns correct directory when Flutter project exists (root)', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).createSync(recursive: true);
        final projectRoot = IOOverrides.runZoned(
          () => runWithOverrides(() => shorebirdEnv.getFlutterProjectRoot()),
          getCurrentDirectory: () => tempDir,
        );
        expect(projectRoot!.path, equals(tempDir.path));
      });

      test(
        'returns correct directory when Flutter project exists (nested)',
        () {
          final tempDir = Directory.systemTemp.createTempSync();
          final nestedDir = Directory(p.join(tempDir.path, 'nested'));
          File(
            p.join(tempDir.path, 'pubspec.yaml'),
          ).createSync(recursive: true);
          final projectRoot = IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getFlutterProjectRoot()),
            getCurrentDirectory: () => nestedDir,
          );
          expect(projectRoot!.path, equals(tempDir.path));
        },
      );
    });

    group('getShorebirdProjectRoot', () {
      test('returns null when no Shorebird project exists', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          IOOverrides.runZoned(
            () =>
                runWithOverrides(() => shorebirdEnv.getShorebirdProjectRoot()),
            getCurrentDirectory: () => tempDir,
          ),
          isNull,
        );
      });

      test(
        'returns correct directory when Shorebird project exists (root)',
        () {
          final tempDir = Directory.systemTemp.createTempSync();
          File(
            p.join(tempDir.path, 'shorebird.yaml'),
          ).createSync(recursive: true);
          final projectRoot = IOOverrides.runZoned(
            () =>
                runWithOverrides(() => shorebirdEnv.getShorebirdProjectRoot()),
            getCurrentDirectory: () => tempDir,
          );
          expect(projectRoot!.path, equals(tempDir.path));
        },
      );

      test(
        'returns correct directory when Flutter project exists (nested)',
        () {
          final tempDir = Directory.systemTemp.createTempSync();
          final nestedDir = Directory(p.join(tempDir.path, 'nested'));
          File(
            p.join(tempDir.path, 'shorebird.yaml'),
          ).createSync(recursive: true);
          final projectRoot = IOOverrides.runZoned(
            () =>
                runWithOverrides(() => shorebirdEnv.getShorebirdProjectRoot()),
            getCurrentDirectory: () => nestedDir,
          );
          expect(projectRoot!.path, equals(tempDir.path));
        },
      );
    });

    group('flutterPinsDirectory', () {
      test('returns correct path', () {
        expect(
          runWithOverrides(() => shorebirdEnv.flutterPinsDirectory.path),
          equals(p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter_pins')),
        );
      });
    });

    group('dartBinaryFile', () {
      test('returns correct path', () {
        platform = platform.copyWith(operatingSystem: NativePlatform.linux);
        expect(
          runWithOverrides(() => shorebirdEnv.dartBinaryFile.path),
          equals(
            p.join(
              shorebirdRoot.path,
              'bin',
              'cache',
              'flutter',
              flutterRevision,
              'bin',
              'dart',
            ),
          ),
        );
        platform = platform.copyWith(operatingSystem: NativePlatform.windows);
        expect(
          runWithOverrides(() => shorebirdEnv.dartBinaryFile.path),
          equals(
            p.join(
              shorebirdRoot.path,
              'bin',
              'cache',
              'flutter',
              flutterRevision,
              'bin',
              'dart.bat',
            ),
          ),
        );
      });
    });

    group('iosPodfileLockFile', () {
      test('returns correct path', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).createSync(recursive: true);
        final podfileLockFile = IOOverrides.runZoned(
          () => runWithOverrides(() => shorebirdEnv.iosPodfileLockFile),
          getCurrentDirectory: () => tempDir,
        );
        expect(
          podfileLockFile.path,
          equals(p.join(tempDir.path, 'ios', 'Podfile.lock')),
        );
      });
    });

    group('iosPodfileLockHash', () {
      group('when file does not exist', () {
        test('returns null', () {
          final projectRoot = Directory.systemTemp.createTempSync();
          File(p.join(projectRoot.path, 'pubspec.yaml')).createSync();
          expect(
            IOOverrides.runZoned(
              () => runWithOverrides(() => shorebirdEnv.iosPodfileLockHash),
              getCurrentDirectory: () => projectRoot,
            ),
            isNull,
          );
        });
      });

      group('when file exists', () {
        late Directory tempDir;
        late String podfileLockHash;

        setUp(() {
          tempDir = Directory.systemTemp.createTempSync();

          // Required to resolve the project root.
          File(
            p.join(tempDir.path, 'pubspec.yaml'),
          ).createSync(recursive: true);

          const podfileLockContents = 'lock file';
          podfileLockHash = sha256
              .convert(utf8.encode(podfileLockContents))
              .toString();
          File(p.join(tempDir.path, 'ios', 'Podfile.lock'))
            ..createSync(recursive: true)
            ..writeAsStringSync(podfileLockContents);
        });

        test('returns correct hash', () {
          final actualHash = IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.iosPodfileLockHash),
            getCurrentDirectory: () => tempDir,
          );
          expect(actualHash, equals(podfileLockHash));
        });
      });
    });

    group('buildDirectory', () {
      test('returns correct path', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).createSync(recursive: true);
        Directory(p.join(tempDir.path, 'build')).createSync(recursive: true);
        final buildDirectory = IOOverrides.runZoned(
          () => runWithOverrides(() => shorebirdEnv.buildDirectory),
          getCurrentDirectory: () => tempDir,
        );
        expect(buildDirectory.path, equals(p.join(tempDir.path, 'build')));
      });
    });

    group('iosSupplementDirectory', () {
      test('returns correct path', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).createSync(recursive: true);
        Directory(
          p.join(tempDir.path, 'build', 'ios', 'shorebird'),
        ).createSync(recursive: true);
        final supplementDirectory = IOOverrides.runZoned(
          () => runWithOverrides(() => shorebirdEnv.iosSupplementDirectory),
          getCurrentDirectory: () => tempDir,
        );
        expect(
          supplementDirectory.path,
          equals(p.join(tempDir.path, 'build', 'ios', 'shorebird')),
        );
      });
    });

    group('macosPodfileLockFile', () {
      test('returns correct path', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).createSync(recursive: true);
        final podfileLockFile = IOOverrides.runZoned(
          () => runWithOverrides(() => shorebirdEnv.macosPodfileLockFile),
          getCurrentDirectory: () => tempDir,
        );
        expect(
          podfileLockFile.path,
          equals(p.join(tempDir.path, 'macos', 'Podfile.lock')),
        );
      });
    });

    group('macosPodfileLockHash', () {
      group('when file does not exist', () {
        test('returns null', () {
          final projectRoot = Directory.systemTemp.createTempSync();
          File(p.join(projectRoot.path, 'pubspec.yaml')).createSync();
          expect(
            IOOverrides.runZoned(
              () => runWithOverrides(() => shorebirdEnv.macosPodfileLockHash),
              getCurrentDirectory: () => projectRoot,
            ),
            isNull,
          );
        });
      });

      group('when file exists', () {
        late Directory tempDir;
        late String podfileLockHash;

        setUp(() {
          tempDir = Directory.systemTemp.createTempSync();

          // Required to resolve the project root.
          File(
            p.join(tempDir.path, 'pubspec.yaml'),
          ).createSync(recursive: true);

          const podfileLockContents = 'lock file';
          podfileLockHash = sha256
              .convert(utf8.encode(podfileLockContents))
              .toString();
          File(p.join(tempDir.path, 'macos', 'Podfile.lock'))
            ..createSync(recursive: true)
            ..writeAsStringSync(podfileLockContents);
        });

        test('returns correct hash', () {
          final actualHash = IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.macosPodfileLockHash),
            getCurrentDirectory: () => tempDir,
          );
          expect(actualHash, equals(podfileLockHash));
        });
      });
    });

    group('flutterBinaryFile', () {
      test('returns correct path', () {
        platform = platform.copyWith(operatingSystem: NativePlatform.linux);
        expect(
          runWithOverrides(() => shorebirdEnv.flutterBinaryFile.path),
          equals(
            p.join(
              shorebirdRoot.path,
              'bin',
              'cache',
              'flutter',
              flutterRevision,
              'bin',
              'flutter',
            ),
          ),
        );
        platform = platform.copyWith(operatingSystem: NativePlatform.windows);
        expect(
          runWithOverrides(() => shorebirdEnv.flutterBinaryFile.path),
          equals(
            p.join(
              shorebirdRoot.path,
              'bin',
              'cache',
              'flutter',
              flutterRevision,
              'bin',
              'flutter.bat',
            ),
          ),
        );
      });
    });

    group('pinned Flutter checkout', () {
      final revision = 'a' * 40;
      final identity = 'b' * 64;
      final catalog = 'c' * 64;
      late File lock;

      setUp(() {
        final internal = p.join(shorebirdRoot.path, 'bin', 'internal');
        File(p.join(internal, 'flutter.version')).writeAsStringSync(revision);
        File(p.join(internal, 'toolchain_security.json')).writeAsStringSync(
          jsonEncode({
            'schema': 'open-shorebird.toolchain-security',
            'contract_version': 2,
            'security_profile': 'hardened',
            'toolchain_id': 'sha256:$identity',
            'development_exceptions': false,
            'release_root': 'AAAA',
            'min_delegations_version': 2,
          }),
        );
        lock = File(p.join(internal, 'shorebird_dart_sdk.pins'))
          ..writeAsStringSync('''
schema open-shorebird.dart-sdk-lock
contract_version 2
engine_revision ${'d' * 40}
dart_sdk_revision ${'e' * 40}
upstream_engine_revision ${'f' * 40}
security_profile hardened
toolchain_id sha256:$identity
diversification_profile_id none
catalog_sha256 $catalog
''');
      });

      test('uses the fixed public managed SDK for the pinned revision', () {
        platform = platform.copyWith(operatingSystem: NativePlatform.linux);
        expect(
          runWithOverrides(() => shorebirdEnv.flutterBinaryFile.path),
          p.join(shorebirdRoot.path, 'flutter', 'bin', 'flutter'),
        );
        final cache = Directory(
          p.join(shorebirdRoot.path, 'flutter', 'bin', 'cache'),
        )..createSync(recursive: true);
        File(p.join(cache.path, 'flutter.version.json')).writeAsStringSync(
          jsonEncode({
            'frameworkRevision': revision,
            'frameworkVersion': '3.44.0',
          }),
        );
        expect(
          runWithOverrides(() => shorebirdEnv.installedFlutterVersion),
          '3.44.0',
        );
        expect(
          runWithOverrides(() => shorebirdEnv.artifactCatalogSha256),
          catalog,
        );
      });

      test('ignores source release metadata in a managed installation', () {
        final internal = lock.parent.path;
        final engine = 'd' * 40;
        File(p.join(internal, 'engine.version')).writeAsStringSync(engine);
        File(p.join(internal, 'flutter.release.json')).writeAsStringSync(
          jsonEncode({
            'flutter_version': '3.50.4',
            'flutter_revision': revision,
            'engine_revision': engine,
          }),
        );
        expect(
          runWithOverrides(() => shorebirdEnv.pinnedFlutterRelease),
          isNull,
        );
      });

      for (final image in ShorebirdSignedApple.values) {
        for (final claim in {
          image.record: '{}',
          '.shorebird-install/cache-authority.json': jsonEncode({
            'build_uid': 501,
            'layout': image.layout,
            'schema_version': 1,
          }),
          'flutter/bin/cache/shorebird/layout': '${image.layout}\n',
        }.entries) {
          test('rejects a public SDK claiming ${image.name} ${claim.key}', () {
            final marker = File(p.join(shorebirdRoot.path, claim.key))
              ..createSync(recursive: true)
              ..writeAsStringSync(claim.value);
            expect(shorebirdSignedAppleClaimed(shorebirdRoot.path), isTrue);
            final failure = throwsA(isA<ToolchainSecurityException>());
            expect(
              () => runWithOverrides(() => shorebirdEnv.artifactCatalogSha256),
              failure,
            );
            marker.deleteSync();
            expect(
              () => runWithOverrides(() => shorebirdEnv.flutterDirectory),
              failure,
            );
          });
        }

        test(
          'a signed ${image.name} marker cannot authorize an unsigned launcher',
          () {
            final root = p.join(shorebirdRoot.path, identity, 'darwin-arm64');
            Directory(root).createSync(recursive: true);
            File(p.join(root, image.record))
              ..createSync(recursive: true)
              ..writeAsStringSync('{}');
            final ran = File(p.join(shorebirdRoot.path, 'launcher-ran'));
            final cli = File(p.join(shorebirdRoot.path, 'shorebird'))
              ..writeAsStringSync('#!/bin/sh\ntouch "${ran.path}"\n');
            if (!Platform.isWindows) {
              expect(Process.runSync('chmod', ['+x', cli.path]).exitCode, 0);
            }
            expect(shorebirdSignedAppleClaimed(root), isTrue);
            expect(shorebirdSignedAppleValid(root, [root], image), isFalse);
            expect(shorebirdSignedAppleValid(root, [cli.path], image), isFalse);
            expect(ran.existsSync(), isFalse);
          },
        );
      }

      test('rejects a different checkout revision or catalog identity', () {
        expect(
          () => runWithOverrides(
            () => shorebirdEnv
                .copyWith(flutterRevisionOverride: '0' * 40)
                .flutterDirectory,
          ),
          throwsA(isA<ToolchainSecurityException>()),
        );
        lock.writeAsStringSync(
          'catalog_sha256 ${'0' * 64}\n',
          mode: FileMode.append,
        );
        expect(
          () => runWithOverrides(() => shorebirdEnv.artifactCatalogSha256),
          throwsA(isA<ToolchainSecurityException>()),
        );
      });
    });

    group('getPubspecYamlFile', () {
      test('returns correct file', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          runWithOverrides(
            () => shorebirdEnv.getPubspecYamlFile(cwd: tempDir).path,
          ),
          equals(p.join(tempDir.path, 'pubspec.yaml')),
        );
      });
    });

    group('getShorebirdYaml', () {
      test('loads the checked-in protocol 3 CA and its update origin', () {
        final tempDir = Directory.systemTemp.createTempSync();
        addTearDown(() => tempDir.deleteSync(recursive: true));
        File(p.join(tempDir.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test-app-id
selection_protocol: 3
base_url: https://127.0.0.1:8443/team/
update_service_ca_der: $certificate
''');
        IOOverrides.runZoned(
          () => runWithOverrides(() {
            final yaml = shorebirdEnv.getShorebirdYaml()!;
            expect(yaml.selectionProtocol, 3);
            expect(yaml.updateServiceCaDer, certificate);
            expect(shorebirdEnv.hostedUri?.origin, 'https://127.0.0.1:8443');
          }),
          getCurrentDirectory: () => tempDir,
        );
      });

      test('rejects keys only the build may write', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test-app-id
security_profile: hardened
security_development_exceptions: true
''');
        expect(
          () => IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getShorebirdYaml()),
            getCurrentDirectory: () => tempDir,
          ),
          throwsA(
            isA<ParsedYamlException>().having(
              (e) => e.message,
              'message',
              startsWith(
                'shorebird.yaml must not set security_profile, '
                'security_development_exceptions.',
              ),
            ),
          ),
        );
      });

      test('parses a shorebird.yaml without reserved keys', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(
          p.join(tempDir.path, 'shorebird.yaml'),
        ).writeAsStringSync('app_id: test-app-id\n');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getShorebirdYaml()),
            getCurrentDirectory: () => tempDir,
          )?.appId,
          'test-app-id',
        );
      });
    });

    group('getPubspecLockFile', () {
      test('returns correct file', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          runWithOverrides(
            () => shorebirdEnv.getPubspecLockFile(cwd: tempDir).path,
          ),
          equals(p.join(tempDir.path, 'pubspec.lock')),
        );
      });
    });

    group('getPubspecYaml', () {
      test('returns null when pubspec.yaml does not exist', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getPubspecYaml()),
            getCurrentDirectory: () => tempDir,
          ),
          isNull,
        );
      });

      test('returns null when error occurs reading pubspec.yaml', () {
        final tempDir = Directory.systemTemp.createTempSync();
        // This is not valid utf8 so readAsString will throw.
        File(
          p.join(tempDir.path, 'pubspec.yaml'),
        ).writeAsBytesSync([999999999999]);
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getPubspecYaml()),
            getCurrentDirectory: () => tempDir,
          ),
          isNull,
        );
      });

      test('returns value when pubspec.yaml exists', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(
          p.join(tempDir.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: test');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getPubspecYaml()),
            getCurrentDirectory: () => tempDir,
          ),
          isA<Pubspec>().having((p) => p.name, 'name', 'test'),
        );
      });

      test('returns value when pubspec.yaml exists '
          'and contains a malformed value', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test
publish_to: yon30c
        ''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.getPubspecYaml()),
            getCurrentDirectory: () => tempDir,
          ),
          isA<Pubspec>()
              .having((p) => p.name, 'name', 'test')
              .having((p) => p.publishTo, 'publishTo', isNull),
        );
      });
    });

    group('hasPubspecYaml', () {
      test('returns false when pubspec.yaml does not exist', () {
        final tempDir = Directory.systemTemp.createTempSync();
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hasPubspecYaml),
            getCurrentDirectory: () => tempDir,
          ),
          isFalse,
        );
      });

      test('returns true when pubspec.yaml does exist', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(
          p.join(tempDir.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: test');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hasPubspecYaml),
            getCurrentDirectory: () => tempDir,
          ),
          isTrue,
        );
      });

      test('returns true even if pubspec.yaml contains malformed values', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test
publish_to: yon30c
        ''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hasPubspecYaml),
            getCurrentDirectory: () => tempDir,
          ),
          isTrue,
        );
      });
    });

    group('hasShorebirdYaml', () {
      test('returns false when shorebird.yaml does not exist', () {
        final tempDir = Directory('temp');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hasShorebirdYaml),
            getCurrentDirectory: () => tempDir,
          ),
          isFalse,
        );
      });

      test('returns true when shorebird.yaml does exist', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(
          p.join(tempDir.path, 'shorebird.yaml'),
        ).writeAsStringSync('app_id: test-app-id');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hasShorebirdYaml),
            getCurrentDirectory: () => tempDir,
          ),
          isTrue,
        );
      });
    });

    group('pubspecContainsShorebirdYaml', () {
      test('returns false when pubspec.yaml does not '
          'contain shorebird.yaml in assets', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(
          p.join(tempDir.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: test');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(
              () => shorebirdEnv.pubspecContainsShorebirdYaml,
            ),
            getCurrentDirectory: () => tempDir,
          ),
          isFalse,
        );
      });

      test('returns false when pubspec.yaml contains empty flutter config', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test
flutter:''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(
              () => shorebirdEnv.pubspecContainsShorebirdYaml,
            ),
            getCurrentDirectory: () => tempDir,
          ),
          isFalse,
        );
      });

      test('returns true when pubspec.yaml does '
          'contain shorebird.yaml in assets', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test
flutter:
  assets:
    - shorebird.yaml
''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(
              () => shorebirdEnv.pubspecContainsShorebirdYaml,
            ),
            getCurrentDirectory: () => tempDir,
          ),
          isTrue,
        );
      });
    });

    group('androidPackageName', () {
      test(
        'returns null when pubspec.yaml does not contain android module',
        () {
          final tempDir = Directory.systemTemp.createTempSync();
          File(
            p.join(tempDir.path, 'pubspec.yaml'),
          ).writeAsStringSync('name: test');
          expect(
            IOOverrides.runZoned(
              () => runWithOverrides(() => shorebirdEnv.androidPackageName),
              getCurrentDirectory: () => tempDir,
            ),
            isNull,
          );
        },
      );

      test('returns correct package name when '
          'pubspec.yaml contains android module', () {
        final tempDir = Directory.systemTemp.createTempSync();
        File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test
flutter:
  module:
    androidPackage: test-package
''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.androidPackageName),
            getCurrentDirectory: () => tempDir,
          ),
          equals('test-package'),
        );
      });
    });

    group('flutterRevision', () {
      test('returns correct revision', () {
        const revision = 'test-revision';
        File(p.join(shorebirdRoot.path, 'bin', 'internal', 'flutter.version'))
          ..createSync(recursive: true)
          ..writeAsStringSync(revision, flush: true);
        expect(
          runWithOverrides(() => shorebirdEnv.flutterRevision),
          equals(revision),
        );
      });

      test('trims revision file content', () {
        const revision = '''

test-revision

\r\n
''';
        File(p.join(shorebirdRoot.path, 'bin', 'internal', 'flutter.version'))
          ..createSync(recursive: true)
          ..writeAsStringSync(revision, flush: true);

        expect(
          runWithOverrides(() => shorebirdEnv.flutterRevision),
          'test-revision',
        );
      });

      test('uses override when provided', () {
        const revision = 'test-revision';
        const override = 'override-revision';
        File(p.join(shorebirdRoot.path, 'bin', 'internal', 'flutter.version'))
          ..createSync(recursive: true)
          ..writeAsStringSync(revision, flush: true);
        expect(
          runWithOverrides(
            () => const ShorebirdEnv(
              flutterRevisionOverride: override,
            ).flutterRevision,
          ),
          equals(override),
        );
      });
    });

    group('pinnedFlutterRelease', () {
      final revision = 'a' * 40;
      final engine = 'b' * 40;
      final release = {
        'flutter_version': '3.50.4',
        'flutter_revision': revision,
        'engine_revision': engine,
      };
      late File metadata;
      late File flutterPin;
      late File enginePin;

      setUp(() {
        final internal = p.join(shorebirdRoot.path, 'bin', 'internal');
        flutterPin = File(p.join(internal, 'flutter.version'))
          ..writeAsStringSync(revision);
        enginePin = File(p.join(internal, 'engine.version'))
          ..writeAsStringSync(engine);
        metadata = File(p.join(internal, 'flutter.release.json'))
          ..writeAsStringSync(jsonEncode(release));
      });

      test('rejects malformed or noncanonical release data', () {
        for (final invalid in [
          '[]',
          '{"flutter_version":"3.50.4"}',
          '{"flutter_version":"3.50.3",${jsonEncode(release).substring(1)}',
          jsonEncode({...release, 'extra': 1}),
          for (final value in [
            null,
            3504,
            '3.50',
            '03.50.4',
            '3.50.4-lts.1',
            '3.50.4+1',
          ])
            jsonEncode({...release, 'flutter_version': value}),
        ]) {
          metadata.writeAsStringSync(invalid);
          expect(
            runWithOverrides(() => shorebirdEnv.pinnedFlutterRelease),
            isNull,
            reason: invalid,
          );
        }
      });

      test('requires two full lowercase hashes even when the files agree', () {
        for (final invalid in ['A' * 40, 'z' * 40, 'a' * 39, 'a' * 41]) {
          flutterPin.writeAsStringSync(invalid);
          metadata.writeAsStringSync(
            jsonEncode({...release, 'flutter_revision': invalid}),
          );
          expect(
            runWithOverrides(() => shorebirdEnv.pinnedFlutterRelease),
            isNull,
          );
          flutterPin.writeAsStringSync(revision);
          enginePin.writeAsStringSync(invalid);
          metadata.writeAsStringSync(
            jsonEncode({...release, 'engine_revision': invalid}),
          );
          expect(
            runWithOverrides(() => shorebirdEnv.pinnedFlutterRelease),
            isNull,
          );
          enginePin.writeAsStringSync(engine);
        }
      });

      test('an override cannot make a stale Flutter pin match', () {
        flutterPin.writeAsStringSync('c' * 40);
        final overridden = shorebirdEnv.copyWith(
          flutterRevisionOverride: revision,
        );
        expect(runWithOverrides(() => overridden.pinnedFlutterRelease), isNull);
      });

      test('a cached engine cannot replace the distribution engine pin', () {
        enginePin.deleteSync();
        final checkout = runWithOverrides(() => shorebirdEnv.flutterDirectory);
        File(p.join(checkout.path, 'bin', 'internal', 'engine.version'))
          ..createSync(recursive: true)
          ..writeAsStringSync(engine);
        expect(
          runWithOverrides(() => shorebirdEnv.pinnedFlutterRelease),
          isNull,
        );
      });
    });

    group('usesShorebirdCodePushPackage', () {
      group('when pubspec.yaml does not contain shorebird_code_push', () {
        setUp(() {
          final tempDir = Directory.systemTemp.createTempSync();
          File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test

dependencies:
  clock: ^1.1.2
  collection: ^1.19.1
  crypto: ^3.0.6
  dart_frog: ^1.2.4
''');
          shorebirdEnv = runWithOverrides(
            () => ShorebirdEnv(flutterProjectRootOverride: tempDir.path),
          );
        });

        test('returns false', () {
          expect(
            runWithOverrides(() => shorebirdEnv.usesShorebirdCodePushPackage),
            isFalse,
          );
        });
      });

      group('when pubspec.yaml contains shorebird_code_push', () {
        setUp(() {
          final tempDir = Directory.systemTemp.createTempSync();
          File(p.join(tempDir.path, 'pubspec.yaml')).writeAsStringSync('''
name: test

dependencies:
  clock: ^1.1.2
  collection: ^1.19.1
  crypto: ^3.0.6
  dart_frog: ^1.2.4
  shorebird_code_push: ^1.0.0
''');
          shorebirdEnv = runWithOverrides(
            () => ShorebirdEnv(flutterProjectRootOverride: tempDir.path),
          );
        });

        test('returns true', () {
          expect(
            runWithOverrides(() => shorebirdEnv.usesShorebirdCodePushPackage),
            isTrue,
          );
        });
      });
    });

    group('shorebirdEngineRevision', () {
      test('returns correct revision', () {
        const engineRevision = 'test-revision';
        File(
            p.join(
              shorebirdRoot.path,
              'bin',
              'cache',
              'flutter',
              flutterRevision,
              'bin',
              'internal',
              'engine.version',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync(engineRevision, flush: true);
        expect(
          runWithOverrides(() => shorebirdEnv.shorebirdEngineRevision),
          equals(engineRevision),
        );
      });

      test('falls back to packaged engine revision metadata', () {
        const engineRevision = 'test-revision';
        File(p.join(shorebirdRoot.path, 'bin', 'internal', 'engine.version'))
          ..createSync(recursive: true)
          ..writeAsStringSync(engineRevision, flush: true);

        expect(
          runWithOverrides(() => shorebirdEnv.shorebirdEngineRevision),
          equals(engineRevision),
        );
      });
    });

    group('devEnvironment', () {
      test('names no Shorebird-hosted service by default', () {
        platform = platform.copyWith(environment: {});
        expect(runWithOverrides(() => devEnvironment), isNull);
        expect(
          runWithOverrides(() => shorebirdEnvironments),
          equals([productionEnvironment]),
        );
      });

      test('is configured explicitly, with derived defaults', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_DEV_HOSTED_URL': ' https://dev.example '},
        );
        expect(
          runWithOverrides(() => devEnvironment),
          equals((
            hostedUrl: 'https://dev.example',
            authServiceUrl: 'https://dev.example/auth',
            consoleUrl: 'https://dev.example',
          )),
        );
        platform = platform.copyWith(environment: devVariables);
        expect(
          runWithOverrides(() => shorebirdEnvironments),
          equals([productionEnvironment, configuredDevEnvironment]),
        );
      });

      test('--dev without a configured server falls back to no dev host', () {
        platform = platform.copyWith(environment: {});
        expect(
          runScoped(
            () => runWithOverrides(() => shorebirdEnv.hostedUri),
            values: {isDevModeRef.overrideWith(() => true)},
          ),
          equals(Uri.parse(ShorebirdEnv.defaultHostedUrl)),
        );
      });
    });

    group('artifactOrigins', () {
      ({ArtifactOriginMode mode, String? mirrorUrl}) originsWith(
        Map<String, String> environment,
      ) {
        platform = platform.copyWith(environment: environment);
        return runWithOverrides(() => shorebirdEnv.artifactOrigins);
      }

      Map<String, String> flutterEnvironmentWith(
        Map<String, String> environment,
      ) {
        platform = platform.copyWith(environment: environment);
        return runWithOverrides(() => shorebirdEnv.flutterArtifactEnvironment);
      }

      Matcher conflict(String reason) => throwsA(
        isA<ArtifactOriginConflict>().having(
          (e) => e.message,
          'message',
          contains(reason),
        ),
      );

      test('is split by default and overrides nothing but the mode', () {
        expect(originsWith({}).mode, ArtifactOriginMode.split);
        expect(
          flutterEnvironmentWith({
            'FLUTTER_STORAGE_BASE_URL': 'https://storage.flutter-io.cn',
            'PUB_HOSTED_URL': 'https://pub.flutter-io.cn',
            'SHOREBIRD_ARTIFACT_BASE_URL': 'https://store.example',
          }),
          equals({'SHOREBIRD_ORIGIN_MODE': 'split'}),
        );
      });

      test('keeps the legacy aliases as an all-in-one mirror', () {
        for (final name in [
          'SHOREBIRD_DOWNLOAD_URL',
          'SHOREBIRD_FLUTTER_STORAGE_BASE_URL',
        ]) {
          expect(
            flutterEnvironmentWith({name: 'https://proxy.example/'}),
            equals({
              'SHOREBIRD_ORIGIN_MODE': 'legacy-mirror',
              'FLUTTER_STORAGE_BASE_URL': 'https://proxy.example',
            }),
            reason: name,
          );
        }
        expect(
          originsWith({
            'FLUTTER_STORAGE_BASE_URL':
                'http://localhost:8080/download.flutter.io',
          }),
          equals((
            mode: ArtifactOriginMode.legacyMirror,
            mirrorUrl: 'http://localhost:8080/download.flutter.io',
          )),
        );
        expect(
          originsWith({'SHOREBIRD_ORIGIN_MODE': 'legacy-mirror'}).mirrorUrl,
          'http://localhost:8080/download.flutter.io',
        );
        expect(
          originsWith({
            'SHOREBIRD_DOWNLOAD_URL': 'https://proxy.example',
            'SHOREBIRD_FLUTTER_STORAGE_BASE_URL': 'https://proxy.example/',
            'FLUTTER_STORAGE_BASE_URL': 'https://proxy.example',
          }).mirrorUrl,
          'https://proxy.example',
        );
      });

      test('diagnoses conflicting overrides', () {
        expect(
          () => originsWith({
            'SHOREBIRD_DOWNLOAD_URL': 'https://a.example',
            'SHOREBIRD_FLUTTER_STORAGE_BASE_URL': 'https://b.example',
          }),
          conflict('Conflicting artifact mirror overrides'),
        );
        expect(
          () => originsWith({
            'SHOREBIRD_ORIGIN_MODE': 'split',
            'SHOREBIRD_DOWNLOAD_URL': 'https://a.example',
          }),
          conflict('SHOREBIRD_ORIGIN_MODE=split conflicts'),
        );
        expect(
          () => originsWith({
            'SHOREBIRD_DOWNLOAD_URL': 'https://a.example',
            'FLUTTER_STORAGE_BASE_URL': 'https://storage.googleapis.com',
          }),
          conflict('Conflicting artifact origins'),
        );
        expect(
          () => originsWith({'SHOREBIRD_ORIGIN_MODE': 'all'}),
          conflict('Unknown SHOREBIRD_ORIGIN_MODE=all'),
        );
      });
    });

    group('downloadUrl', () {
      test('prefers SHOREBIRD_MAVEN_BASE_URL', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_MAVEN_BASE_URL': 'https://maven.example/',
            'SHOREBIRD_DOWNLOAD_URL': 'https://proxy.example',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.downloadUrl),
          equals('https://maven.example'),
        );
      });

      test('defaults to the open artifact proxy', () {
        expect(
          runWithOverrides(() => shorebirdEnv.downloadUrl),
          equals('http://localhost:8080/download.flutter.io'),
        );
      });

      test('returns SHOREBIRD_DOWNLOAD_URL when set', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_DOWNLOAD_URL': 'http://localhost:8080',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.downloadUrl),
          equals('http://localhost:8080'),
        );
      });

      test('strips a trailing slash', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_DOWNLOAD_URL': 'https://mirror.example.com/sb/',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.downloadUrl),
          equals('https://mirror.example.com/sb'),
        );
      });

      test('ignores an empty SHOREBIRD_DOWNLOAD_URL', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_DOWNLOAD_URL': ''},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.downloadUrl),
          equals('http://localhost:8080/download.flutter.io'),
        );
      });

      test('ignores FLUTTER_STORAGE_BASE_URL', () {
        platform = platform.copyWith(
          environment: {
            'FLUTTER_STORAGE_BASE_URL': 'https://storage.flutter-io.cn',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.downloadUrl),
          equals('http://localhost:8080/download.flutter.io'),
        );
      });
    });

    group('flutterGitUrl', () {
      test('defaults to the Shorebird Flutter fork on GitHub', () {
        expect(
          runWithOverrides(() => shorebirdEnv.flutterGitUrl),
          equals('https://github.com/tony-cloud/flutter.git'),
        );
      });

      test('returns SHOREBIRD_FLUTTER_GIT_URL when set', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_FLUTTER_GIT_URL': 'https://git.example.com/flutter.git',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.flutterGitUrl),
          equals('https://git.example.com/flutter.git'),
        );
      });

      test('ignores an empty SHOREBIRD_FLUTTER_GIT_URL', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_FLUTTER_GIT_URL': ''},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.flutterGitUrl),
          equals(defaultFlutterGitUrl),
        );
      });
    });

    group('bundletoolUrl', () {
      test('defaults to the bundletool GitHub release', () {
        expect(
          runWithOverrides(() => shorebirdEnv.bundletoolUrl),
          equals(defaultBundletoolUrl),
        );
      });

      test('returns SHOREBIRD_BUNDLETOOL_URL when set', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_BUNDLETOOL_URL': 'https://mirror.example.com/bt.jar',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.bundletoolUrl),
          equals('https://mirror.example.com/bt.jar'),
        );
      });

      test('ignores an empty SHOREBIRD_BUNDLETOOL_URL', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_BUNDLETOOL_URL': ''},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.bundletoolUrl),
          equals(defaultBundletoolUrl),
        );
      });
    });

    group('hostedUrl', () {
      test('returns hosted url from env if available', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_HOSTED_URL': 'https://example.com'},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.hostedUri),
          equals(Uri.parse('https://example.com')),
        );
      });

      test('falls back to shorebird.yaml', () {
        final directory = Directory.systemTemp.createTempSync();
        File(p.join(directory.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test-id
base_url: https://example.com''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hostedUri),
            getCurrentDirectory: () => directory,
          ),
          equals(Uri.parse('https://example.com')),
        );
      });

      group('with --dev', () {
        R runInDevMode<R>(R Function() body) => runScoped(
          () => runWithOverrides(body),
          values: {isDevModeRef.overrideWith(() => true)},
        );

        test('returns the dev server over shorebird.yaml', () {
          platform = platform.copyWith(environment: devVariables);
          final directory = Directory.systemTemp.createTempSync();
          File(p.join(directory.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test-id
base_url: https://example.com''');
          expect(
            IOOverrides.runZoned(
              () => runInDevMode(() => shorebirdEnv.hostedUri),
              getCurrentDirectory: () => directory,
            ),
            equals(Uri.parse(devHostedUrl)),
          );
        });

        test('returns hosted url from env if available', () {
          platform = platform.copyWith(
            environment: {'SHOREBIRD_HOSTED_URL': 'https://example.com'},
          );
          expect(
            runInDevMode(() => shorebirdEnv.hostedUri),
            equals(Uri.parse('https://example.com')),
          );
        });
      });

      test('defaults to the open server', () {
        expect(
          runWithOverrides(() => shorebirdEnv.hostedUri),
          equals(Uri.parse(ShorebirdEnv.defaultHostedUrl)),
        );
      });

      test('prefers env over shorebird.yaml and user config', () {
        final directory = Directory.systemTemp.createTempSync();
        File(p.join(directory.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test-id
base_url: https://yaml.example.com''');
        userConfig.setHostedUri(Uri.parse('https://config.example.com'));
        platform = platform.copyWith(
          environment: {'SHOREBIRD_HOSTED_URL': 'https://env.example.com'},
        );

        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hostedUri),
            getCurrentDirectory: () => directory,
          ),
          equals(Uri.parse('https://env.example.com')),
        );
      });

      test('persists hosted url from env to user config', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_HOSTED_URL': 'https://env.example.com'},
        );

        runWithOverrides(shorebirdEnv.persistHostedUriFromEnvironment);

        expect(
          userConfig.hostedUri,
          equals(Uri.parse('https://env.example.com')),
        );
      });

      test('defaults to the open self-hosted server URL', () {
        expect(
          runWithOverrides(() => shorebirdEnv.hostedUri),
          equals(Uri.parse(ShorebirdEnv.defaultHostedUrl)),
        );
      });

      test('falls back to default when unable to read shorebird.yaml', () {
        final directory = Directory.systemTemp.createTempSync();
        // This is not valid utf8 so readAsString will throw.
        File(
          p.join(directory.path, 'shorebird.yaml'),
        ).writeAsBytesSync([999999999999]);

        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.hostedUri),
            getCurrentDirectory: () => directory,
          ),
          equals(Uri.parse(ShorebirdEnv.defaultHostedUrl)),
        );
      });
    });

    group('canAcceptUserInput', () {
      late Stdin stdin;
      late Stdout stdout;

      setUp(() {
        stdin = MockStdin();
        stdout = MockStdout();
        when(() => stdout.hasTerminal).thenReturn(true);
      });

      bool canAcceptUserInput() => IOOverrides.runZoned(
        () => runWithOverrides(() => shorebirdEnv.canAcceptUserInput),
        stdin: () => stdin,
        stdout: () => stdout,
      );

      group('when stdin has terminal', () {
        setUp(() {
          when(() => stdin.hasTerminal).thenReturn(true);
        });

        group('when not running on CI', () {
          setUp(() {
            platform = platform.copyWith(environment: {});
          });

          test('returns true', () {
            expect(canAcceptUserInput(), isTrue);
          });
        });

        group('when running on CI', () {
          setUp(() {
            platform = platform.copyWith(environment: {'CI': ''});
          });

          test('returns false', () {
            expect(canAcceptUserInput(), isFalse);
          });
        });

        // e.g. stdout redirected to /dev/null, or a PTY with no window size.
        // mason_logger's prompts require stdout.hasTerminal.
        group('when stdout has no terminal', () {
          setUp(() {
            platform = platform.copyWith(environment: {});
            when(() => stdout.hasTerminal).thenReturn(false);
          });

          test('returns false', () {
            expect(canAcceptUserInput(), isFalse);
          });
        });
      });

      group('when stdin has no terminal', () {
        setUp(() {
          when(() => stdin.hasTerminal).thenReturn(false);
        });

        test('returns false', () {
          expect(canAcceptUserInput(), isFalse);
        });
      });
    });

    group('authServiceUri', () {
      test('returns default URI when env var is not set', () {
        platform = platform.copyWith(environment: {});
        expect(
          runWithOverrides(() => shorebirdEnv.authServiceUri),
          equals(Uri.parse(ShorebirdEnv.defaultAuthServiceUrl)),
        );
      });

      test('returns URI from env var when set', () {
        platform = platform.copyWith(
          environment: {
            'AUTH_SERVICE_URL': 'https://custom-auth.example.com',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.authServiceUri),
          equals(Uri.parse('https://custom-auth.example.com')),
        );
      });

      test('follows SHOREBIRD_HOSTED_URL to its auth service', () {
        platform = platform.copyWith(
          environment: {...devVariables, 'SHOREBIRD_HOSTED_URL': devHostedUrl},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.authServiceUri),
          equals(Uri.parse(devAuthServiceUrl)),
        );
      });

      test('follows base_url in shorebird.yaml to its auth service', () {
        platform = platform.copyWith(environment: devVariables);
        final directory = Directory.systemTemp.createTempSync();
        File(p.join(directory.path, 'shorebird.yaml')).writeAsStringSync('''
app_id: test-id
base_url: $devHostedUrl''');
        expect(
          IOOverrides.runZoned(
            () => runWithOverrides(() => shorebirdEnv.authServiceUri),
            getCurrentDirectory: () => directory,
          ),
          equals(Uri.parse(devAuthServiceUrl)),
        );
      });

      test('ignores an empty AUTH_SERVICE_URL', () {
        platform = platform.copyWith(
          environment: {
            ...devVariables,
            'SHOREBIRD_HOSTED_URL': devHostedUrl,
            'AUTH_SERVICE_URL': '',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.authServiceUri),
          equals(Uri.parse(devAuthServiceUrl)),
        );
      });

      test('is the default for a server Shorebird does not host', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_HOSTED_URL': 'http://localhost:8080'},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.authServiceUri),
          equals(Uri.parse(defaultAuthServiceUrl)),
        );
      });

      group('with --dev', () {
        R runInDevMode<R>(R Function() body) => runScoped(
          () => runWithOverrides(body),
          values: {isDevModeRef.overrideWith(() => true)},
        );

        test('follows SHOREBIRD_HOSTED_URL over --dev', () {
          platform = platform.copyWith(
            environment: {'SHOREBIRD_HOSTED_URL': 'http://localhost:8080'},
          );
          expect(
            runInDevMode(() => shorebirdEnv.authServiceUri),
            equals(Uri.parse(defaultAuthServiceUrl)),
          );
        });

        test('returns the dev auth service', () {
          platform = platform.copyWith(environment: devVariables);
          expect(
            runInDevMode(() => shorebirdEnv.authServiceUri),
            equals(Uri.parse(devAuthServiceUrl)),
          );
        });

        test('returns URI from env var when set', () {
          platform = platform.copyWith(
            environment: {
              'AUTH_SERVICE_URL': 'https://custom-auth.example.com',
            },
          );
          expect(
            runInDevMode(() => shorebirdEnv.authServiceUri),
            equals(Uri.parse('https://custom-auth.example.com')),
          );
        });
      });
    });

    group('useLegacyAuthFlow', () {
      test('uses the open server callback by default', () {
        expect(runWithOverrides(() => shorebirdEnv.useLegacyAuthFlow), isTrue);
      });

      test('allows standard OAuth on a self-hosted server', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_AUTH_FLOW': 'oauth'},
        );
        expect(runWithOverrides(() => shorebirdEnv.useLegacyAuthFlow), isFalse);
      });

      test('allows legacy login at another auth URL', () {
        platform = platform.copyWith(
          environment: {
            'AUTH_SERVICE_URL': 'https://open.example.com/login-service',
            'SHOREBIRD_AUTH_FLOW': 'legacy',
          },
        );
        expect(runWithOverrides(() => shorebirdEnv.useLegacyAuthFlow), isTrue);
      });

      test(
        'uses standard OAuth for an explicitly configured hosted service',
        () {
          platform = platform.copyWith(
            environment: {
              'AUTH_SERVICE_URL': 'https://auth.example.com',
            },
          );
          expect(
            runWithOverrides(() => shorebirdEnv.useLegacyAuthFlow),
            isFalse,
          );
        },
      );
    });

    group('hostedEnvironment', () {
      test('is production by default', () {
        platform = platform.copyWith(environment: {});
        expect(
          runWithOverrides(() => shorebirdEnv.hostedEnvironment),
          equals(productionEnvironment),
        );
      });

      test('matches SHOREBIRD_HOSTED_URL by host', () {
        platform = platform.copyWith(
          environment: {
            ...devVariables,
            'SHOREBIRD_HOSTED_URL': '$devHostedUrl/',
          },
        );
        expect(
          runWithOverrides(() => shorebirdEnv.hostedEnvironment),
          equals(configuredDevEnvironment),
        );
      });

      test('ignores an empty SHOREBIRD_HOSTED_URL', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_HOSTED_URL': ''},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.hostedEnvironment),
          equals(productionEnvironment),
        );
      });

      test('is null for a server Shorebird does not host', () {
        platform = platform.copyWith(
          environment: {'SHOREBIRD_HOSTED_URL': 'http://localhost:9090'},
        );
        expect(
          runWithOverrides(() => shorebirdEnv.hostedEnvironment),
          isNull,
        );
      });
    });

    group('authServiceMismatch', () {
      String? mismatchWith(Map<String, String> environment) {
        platform = platform.copyWith(
          environment: {...devVariables, ...environment},
        );
        return runWithOverrides(() => shorebirdEnv.authServiceMismatch);
      }

      test('is null by default', () {
        expect(mismatchWith({}), isNull);
      });

      test('is null when the auth service follows the server', () {
        expect(mismatchWith({'SHOREBIRD_HOSTED_URL': devHostedUrl}), isNull);
      });

      test('is null when AUTH_SERVICE_URL matches the server', () {
        expect(
          mismatchWith({
            'SHOREBIRD_HOSTED_URL': devHostedUrl,
            'AUTH_SERVICE_URL': devAuthServiceUrl,
          }),
          isNull,
        );
      });

      test('names the auth service a Shorebird server accepts', () {
        expect(
          mismatchWith({
            'SHOREBIRD_HOSTED_URL': devHostedUrl,
            'AUTH_SERVICE_URL': defaultAuthServiceUrl,
          }),
          equals(
            'api-dev.operator.example accepts tokens from '
            '$devAuthServiceUrl, but AUTH_SERVICE_URL is '
            'http://localhost:8080/auth. Unset AUTH_SERVICE_URL (or set it '
            'to $devAuthServiceUrl), then run shorebird login.',
          ),
        );
      });

      test(
        'asks for AUTH_SERVICE_URL for a server Shorebird does not host',
        () {
          expect(
            mismatchWith({'SHOREBIRD_HOSTED_URL': 'http://localhost:9090'}),
            equals(
              'localhost is not a Shorebird-hosted server, so the CLI signed '
              'in with http://localhost:8080/auth. If localhost uses another '
              'auth service, set AUTH_SERVICE_URL to it, then run shorebird '
              'login.',
            ),
          );
        },
      );

      test('is null for another server when AUTH_SERVICE_URL is set', () {
        expect(
          mismatchWith({
            'SHOREBIRD_HOSTED_URL': 'http://localhost:8080',
            'AUTH_SERVICE_URL': 'http://localhost:3002',
          }),
          isNull,
        );
      });
    });

    group('isRunningOnCI', () {
      test('returns true if BOT variable is "true"', () {
        platform = platform.copyWith(environment: {'BOT': 'true'});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if TRAVIS variable is "true"', () {
        platform = platform.copyWith(environment: {'TRAVIS': 'true'});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if CONTINUOUS_INTEGRATION variable is "true"', () {
        platform = platform.copyWith(
          environment: {'CONTINUOUS_INTEGRATION': 'true'},
        );
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if CI variable is set', () {
        platform = platform.copyWith(environment: {'CI': ''});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if APPVEYOR variable is set', () {
        platform = platform.copyWith(environment: {'APPVEYOR': ''});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if CIRRUS_CI variable is set', () {
        platform = platform.copyWith(environment: {'CIRRUS_CI': ''});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test(
        '''returns true if AWS_REGION and CODEBUILD_INITIATOR variables are set''',
        () {
          platform = platform.copyWith(
            environment: {'AWS_REGION': '', 'CODEBUILD_INITIATOR': ''},
          );
          expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
        },
      );

      test('returns true if JENKINS_URL variable is set', () {
        platform = platform.copyWith(environment: {'JENKINS_URL': ''});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if GITHUB_ACTIONS variable is set', () {
        platform = platform.copyWith(environment: {'GITHUB_ACTIONS': ''});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns true if TF_BUILD is set', () {
        platform = platform.copyWith(environment: {'TF_BUILD': 'True'});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isTrue);
      });

      test('returns false if no relevant environment variables are set', () {
        platform = platform.copyWith(environment: {});
        expect(runWithOverrides(() => shorebirdEnv.isRunningOnCI), isFalse);
      });
    });
  });
}
