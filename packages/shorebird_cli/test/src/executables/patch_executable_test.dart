import 'dart:ffi' show Abi;
import 'dart:io' hide Platform;

import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';

void main() {
  useTempWorkingDirectory();
  group('PatchExecutable', () {
    late LocalAbi processAbi;
    late Cache cache;
    late Directory cacheArtifactDirectory;
    late TestNativePlatform platform;
    late ShorebirdProcess shorebirdProcess;
    late ShorebirdProcessResult patchProcessResult;
    late PatchExecutable patchExecutable;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          abiRef.overrideWith(() => processAbi),
          cacheRef.overrideWith(() => cache),
          platformRef.overrideWith(() => platform),
          processRef.overrideWith(() => shorebirdProcess),
          patchExecutableRef.overrideWith(() => patchExecutable),
          toolchainSecurityRef.overrideWith(
            () => ToolchainSecurity.legacyToolchain,
          ),
        },
      );
    }

    setUp(() {
      processAbi = const TestDesktopAbi();
      patchExecutable = PatchExecutable();
      shorebirdProcess = MockShorebirdProcess();
      platform = TestNativePlatform(operatingSystem: NativePlatform.linux);

      when(
        () => shorebirdProcess.run(
          any(that: matches(r'patch(?:\.exe)?$')),
          any(),
          runInShell: any(named: 'runInShell'),
        ),
      ).thenAnswer((invocation) async {
        final args = invocation.positionalArguments[1] as List<String>;
        final diffPath = args[2];
        File(diffPath)
          ..createSync(recursive: true)
          ..writeAsStringSync('diff');
        return patchProcessResult;
      });
      patchProcessResult = MockShorebirdProcessResult();
      when(() => patchProcessResult.exitCode).thenReturn(ExitCode.success.code);

      cacheArtifactDirectory = Directory.systemTemp.createTempSync();
      cache = MockCache();
      when(
        () => cache.getArtifactDirectory(any()),
      ).thenReturn(cacheArtifactDirectory);
      when(() => cache.updateAll()).thenAnswer((_) async {});
    });

    test('runs the correct program', () async {
      final tmpDir = Directory.systemTemp.createTempSync();
      final releaseArtifactFile = File(p.join(tmpDir.path, 'release_artifact'))
        ..createSync(recursive: true);
      final patchArtifactFile = File(p.join(tmpDir.path, 'patch_artifact'))
        ..createSync(recursive: true);

      await runWithOverrides(
        () => patchExecutable.run(
          releaseArtifactPath: releaseArtifactFile.path,
          patchArtifactPath: patchArtifactFile.path,
          diffPath: p.join(tmpDir.path, 'diff.patch'),
        ),
      );

      verify(
        () => shorebirdProcess.run(
          p.join(cacheArtifactDirectory.path, 'patch'),
          any(
            that: containsAllInOrder([
              releaseArtifactFile.path,
              patchArtifactFile.path,
              endsWith('diff.patch'),
            ]),
          ),
          runInShell: false,
        ),
      ).called(1);
    });

    for (final os in ['linux', 'windows']) {
      test('invokes the isolated native ARM64 $os host tool', () async {
        processAbi = TestDesktopAbi(
          os == 'linux' ? Abi.linuxArm64 : Abi.windowsArm64,
        );
        platform = platform.copyWith(operatingSystem: os);
        await runWithOverrides(
          () => patchExecutable.run(
            releaseArtifactPath: 'release',
            patchArtifactPath: 'patch',
            diffPath: p.join(cacheArtifactDirectory.path, 'diff'),
          ),
        );
        verify(
          () => shorebirdProcess.run(
            p.join(
              cacheArtifactDirectory.path,
              '$os-arm64',
              os == 'windows' ? 'patch.exe' : 'patch',
            ),
            any(),
            runInShell: false,
          ),
        ).called(1);
      });
    }

    test('throws error when creating diff fails', () async {
      const stdout = 'uh oh';
      const stderr = 'oops something went wrong';
      when(() => patchProcessResult.exitCode).thenReturn(1);
      when(() => patchProcessResult.stderr).thenReturn(stderr);
      when(() => patchProcessResult.stdout).thenReturn(stdout);

      when(
        () => shorebirdProcess.run(
          any(that: matches(r'patch(?:\.exe)?$')),
          any(),
          runInShell: any(named: 'runInShell'),
        ),
      ).thenAnswer((_) async => patchProcessResult);

      await expectLater(
        () => runWithOverrides(
          () => patchExecutable.run(
            releaseArtifactPath: 'release',
            patchArtifactPath: 'patch',
            diffPath: 'diff',
          ),
        ),
        throwsA(
          isA<PatchFailedException>().having(
            (e) => e.toString(),
            'exception',
            'Failed to create diff (exit code 1). \n'
                '  stdout: $stdout\n'
                '  stderr: $stderr',
          ),
        ),
      );
    });

    group('when the process exits with code -1073741515', () {
      setUp(() {
        const stdout = 'uh oh';
        const stderr = 'oops something went wrong';
        when(() => patchProcessResult.exitCode).thenReturn(-1073741515);
        when(() => patchProcessResult.stderr).thenReturn(stderr);
        when(() => patchProcessResult.stdout).thenReturn(stdout);

        when(
          () => shorebirdProcess.run(
            any(that: matches(r'patch(?:\.exe)?$')),
            any(),
            runInShell: any(named: 'runInShell'),
          ),
        ).thenAnswer((_) async => patchProcessResult);
      });

      group('when on windows', () {
        setUp(() {
          platform = platform.copyWith(operatingSystem: NativePlatform.windows);
        });

        test('throws a missing C++ runtime exception', () async {
          await expectLater(
            () => runWithOverrides(
              () => patchExecutable.run(
                releaseArtifactPath: 'release',
                patchArtifactPath: 'patch',
                diffPath: 'diff',
              ),
            ),
            throwsA(
              isA<PatchFailedException>().having(
                (e) => e.toString(),
                'exception',
                contains(
                  '''This error code indicates that the Microsoft C++ runtime (VCRUNTIME140.dll) could not be found.''',
                ),
              ),
            ),
          );
        });
      });

      group('when not on windows', () {
        setUp(() {
          platform = platform.copyWith(operatingSystem: NativePlatform.linux);
        });

        test('does not add the Windows specific message', () async {
          await expectLater(
            () => runWithOverrides(
              () => patchExecutable.run(
                releaseArtifactPath: 'release',
                patchArtifactPath: 'patch',
                diffPath: 'diff',
              ),
            ),
            throwsA(
              isA<PatchFailedException>().having(
                (e) => e.toString(),
                'exception',
                isNot(
                  contains(
                    '''This indicates that the Microsoft C++ runtime (VCRUNTIME140.dll) could not be found.''',
                  ),
                ),
              ),
            ),
          );
        });
      });
    });
  });
}
