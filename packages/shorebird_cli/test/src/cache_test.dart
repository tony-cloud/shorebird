import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:platform/testing.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_builder/shorebird_tracer.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/cache_pruning.dart';
import 'package:shorebird_cli/src/checksum_checker.dart';
import 'package:shorebird_cli/src/flutter_download_access.dart';
import 'package:shorebird_cli/src/flutter_version_constraints.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/pinned_checksums.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:test/test.dart';

import 'fakes.dart';
import 'helpers.dart';
import 'mocks.dart';

class _MockPreviewLock extends Mock implements RandomAccessFile {}

void main() {
  useTempWorkingDirectory();
  group(Cache, () {
    const downloadTokenAudience = 'https://download.shorebird.dev';
    const shorebirdEngineRevision = 'test-revision';
    const bundletoolUrl =
        'https://github.com/google/bundletool/releases/download/${BundleToolArtifact.version}/bundletool-all-${BundleToolArtifact.version}.jar';

    late LocalAbi mockAbi;
    late ArtifactManager artifactManager;
    late Cache cache;
    late ChecksumChecker checksumChecker;
    late Directory shorebirdRoot;
    late Directory flutterDirectory;
    late FlutterDownloadAccess flutterDownloadAccess;
    late http.Client httpClient;
    late ShorebirdLogger logger;
    late TestNativePlatform platform;
    late Process chmodProcess;
    late Progress progress;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdFlutter shorebirdFlutter;
    late ShorebirdProcess shorebirdProcess;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        () => body(),
        values: {
          abiRef.overrideWith(() => mockAbi),
          artifactManagerRef.overrideWith(() => artifactManager),
          cacheRef.overrideWith(() => cache),
          checksumCheckerRef.overrideWith(() => checksumChecker),
          flutterDownloadAccessRef.overrideWith(() => flutterDownloadAccess),
          httpClientRef.overrideWith(() => httpClient),
          loggerRef.overrideWith(() => logger),
          platformRef.overrideWith(() => platform),
          processRef.overrideWith(() => shorebirdProcess),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
          shorebirdFlutterRef.overrideWith(() => shorebirdFlutter),
          shorebirdTracerRef.overrideWith(ShorebirdTracer.new),
          toolchainSecurityRef.overrideWith(
            () => ToolchainSecurity.load(shorebirdRoot),
          ),
        },
      );
    }

    /// Switches the platform to [operatingSystem] and rebuilds [cache], which
    /// captures the platform when its artifacts are registered.
    void setOperatingSystem(String operatingSystem) {
      platform = platform.copyWith(operatingSystem: operatingSystem);
      cache = runWithOverrides(Cache.new);
    }

    setUpAll(() {
      registerFallbackValue(Directory(''));
      registerFallbackValue(File(''));
      registerFallbackValue(FakeBaseRequest());
    });

    setUp(() {
      mockAbi = MockAbi();
      artifactManager = MockArtifactManager();
      chmodProcess = MockProcess();
      checksumChecker = MockChecksumChecker();
      flutterDownloadAccess = MockFlutterDownloadAccess();
      when(
        () => flutterDownloadAccess.downloadTokenAudience,
      ).thenReturn(downloadTokenAudience);
      httpClient = MockHttpClient();
      logger = MockShorebirdLogger();
      platform = TestNativePlatform(
        environment: {Cache.legacyAotToolsEnvironmentVariable: '1'},
        operatingSystem: NativePlatform.macOS,
      );
      progress = MockProgress();
      shorebirdEnv = MockShorebirdEnv();
      shorebirdFlutter = MockShorebirdFlutter();
      shorebirdProcess = MockShorebirdProcess();

      when(() => mockAbi.current).thenReturn(Abi.macosX64);
      when(
        () => shorebirdFlutter.resolveFlutterVersion(any()),
      ).thenAnswer((_) async => null);

      shorebirdRoot = Directory.systemTemp.createTempSync();
      flutterDirectory = Directory.systemTemp.createTempSync();
      when(
        () => artifactManager.extractZip(
          zipFile: any(named: 'zipFile'),
          outputDirectory: any(named: 'outputDirectory'),
        ),
      ).thenAnswer((invocation) async {
        (invocation.namedArguments[#outputDirectory] as Directory).createSync(
          recursive: true,
        );
      });
      when(() => logger.progress(any())).thenReturn(progress);
      when(
        () => shorebirdEnv.shorebirdEngineRevision,
      ).thenReturn(shorebirdEngineRevision);
      when(
        () => shorebirdEnv.flutterRevision,
      ).thenReturn('test-flutter-revision');
      when(() => shorebirdEnv.shorebirdRoot).thenReturn(shorebirdRoot);
      when(() => shorebirdEnv.flutterDirectory).thenReturn(flutterDirectory);
      when(() => shorebirdEnv.downloadUrl).thenReturn(defaultDownloadUrl);
      when(() => shorebirdEnv.bundletoolUrl).thenReturn(defaultBundletoolUrl);

      when(
        () => shorebirdProcess.start(any(), any()),
      ).thenAnswer((_) async => chmodProcess);
      when(
        () => chmodProcess.exitCode,
      ).thenAnswer((_) async => ExitCode.success.code);
      when(() => httpClient.send(any())).thenAnswer(
        (_) async => http.StreamedResponse(
          Stream.value(ZipEncoder().encode(Archive())),
          HttpStatus.ok,
        ),
      );
      when(() => checksumChecker.checkFile(any(), any())).thenReturn(true);

      cache = runWithOverrides(Cache.new);
    });

    test('can be instantiated w/out args', () {
      expect(Cache.new, returnsNormally);
    });

    group(CacheUpdateFailure, () {
      test('overrides toString', () {
        const exception = CacheUpdateFailure('test');
        expect(exception.toString(), equals('CacheUpdateFailure: test'));
      });
    });

    group('getArtifactDirectory', () {
      test('returns correct directory', () {
        final directory = runWithOverrides(
          () => cache.getArtifactDirectory('test'),
        );
        expect(
          directory.path.endsWith(p.join('bin', 'cache', 'artifacts', 'test')),
          isTrue,
        );
      });

      for (final unsafe in ['..', '../escape', 'a/b', r'a\b', '/abs', '']) {
        test('rejects path traversal "$unsafe"', () {
          expect(
            () => runWithOverrides(() => cache.getArtifactDirectory(unsafe)),
            throwsA(isA<FormatException>()),
          );
        });
      }
    });

    group('getPreviewDirectory', () {
      test('returns correct directory', () {
        final directory = runWithOverrides(
          () => cache.getPreviewDirectory('test'),
        );
        expect(
          directory.path.endsWith(p.join('bin', 'cache', 'previews', 'test')),
          isTrue,
        );
      });

      for (final unsafe in ['..', '../../escape', 'a/b', r'a\b', '/abs', '']) {
        test('rejects path traversal "$unsafe"', () {
          expect(
            () => runWithOverrides(() => cache.getPreviewDirectory(unsafe)),
            throwsA(isA<FormatException>()),
          );
        });
      }
    });

    group('artifactBaseUrl', () {
      test('uses the default open artifact mirror root', () {
        final url = runWithOverrides(() => cache.artifactBaseUrl);
        expect(
          url,
          equals(Cache.defaultArtifactBaseUrl),
        );
      });

      test('uses SHOREBIRD_ARTIFACT_BASE_URL when set', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_ARTIFACT_BASE_URL':
                'https://artifacts.example.com/open/',
          },
        );

        final url = runWithOverrides(() => cache.artifactBaseUrl);
        expect(url, equals('https://artifacts.example.com/open'));
      });

      test('can override the storage base URL and bucket separately', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_STORAGE_BASE_URL': 'https://storage.example.com/',
            'SHOREBIRD_STORAGE_BUCKET': '/open-shorebird/',
          },
        );

        final url = runWithOverrides(() => cache.artifactBaseUrl);
        expect(url, equals('https://storage.example.com/open-shorebird'));
      });

      test('builds per-engine artifact URLs from the configured root', () {
        platform = platform.copyWith(
          environment: {
            'SHOREBIRD_ARTIFACT_BASE_URL':
                'https://artifacts.example.com/open/',
          },
        );

        final url = runWithOverrides(
          () => cache.shorebirdArtifactUrl('patch-linux-x64.zip'),
        );
        expect(
          url,
          equals(
            'https://artifacts.example.com/open/shorebird/'
            '$shorebirdEngineRevision/patch-linux-x64.zip',
          ),
        );
      });
    });

    group('clear', () {
      test('deletes the cache directory', () async {
        final shorebirdCacheDirectory = runWithOverrides(
          () => Cache.shorebirdCacheDirectory,
        )..createSync(recursive: true);
        expect(shorebirdCacheDirectory.existsSync(), isTrue);
        await runWithOverrides(cache.clear);
        expect(shorebirdCacheDirectory.existsSync(), isFalse);
      });

      // Regression test for https://github.com/tony-cloud/shorebird/issues/2233:
      // clear used to delete the logs directory too, and the logger writes
      // there while the command runs, so the delete failed.
      test('does not delete the logs directory', () async {
        final logsDirectory = Directory.systemTemp.createTempSync(
          'shorebird_logs',
        );
        addTearDown(() => logsDirectory.deleteSync(recursive: true));
        final logFile = File(p.join(logsDirectory.path, 'shorebird.log'))
          ..createSync(recursive: true);
        when(() => shorebirdEnv.logsDirectory).thenReturn(logsDirectory);
        runWithOverrides(
          () => Cache.shorebirdCacheDirectory,
        ).createSync(recursive: true);

        await runWithOverrides(cache.clear);

        expect(logFile.existsSync(), isTrue);
      });

      test('does nothing if directory does not exist', () {
        final shorebirdCacheDirectory = runWithOverrides(
          () => Cache.shorebirdCacheDirectory,
        );
        expect(shorebirdCacheDirectory.existsSync(), isFalse);
        unawaited(runWithOverrides(cache.clear));
        expect(shorebirdCacheDirectory.existsSync(), isFalse);
      });
    });

    group('pruneUnusedReleaseArtifacts', () {
      final now = DateTime(2026, 10, 9);

      FileSystemEntity entry(String name, {required Duration age}) {
        final path = runWithOverrides(
          () => p.join(Cache.shorebirdReleaseArtifactsDirectory.path, name),
        );
        return (File(path)..createSync(recursive: true))
          ..setLastModifiedSync(now.subtract(age));
      }

      List<String> prune() => withClock(
        Clock.fixed(now),
        () => runWithOverrides(() => cache.pruneUnusedReleaseArtifacts()),
      );

      test('does nothing when there is no release artifact cache', () {
        expect(prune(), isEmpty);
      });

      test('removes release artifacts unused for longer than the max age', () {
        final stale = entry('1-a', age: const Duration(days: 31));
        final recent = entry('2-b', age: const Duration(days: 29));

        expect(prune(), equals([stale.path]));
        expect(recent.existsSync(), isTrue);
      });

      test('removes downloads left behind for over a day', () {
        final abandoned = entry(
          '${Cache.releaseArtifactDownloadPrefix}abc',
          age: const Duration(days: 2),
        );
        final inProgress = entry(
          '${Cache.releaseArtifactDownloadPrefix}def',
          age: const Duration(hours: 1),
        );

        expect(prune(), equals([abandoned.path]));
        expect(inProgress.existsSync(), isTrue);
      });
    });

    group('pruneUnusedPreviews', () {
      final now = DateTime(2026, 10, 9);

      /// Creates a cached preview artifact last used [age] ago.
      FileSystemEntity preview(
        String app,
        String name, {
        required Duration age,
        bool isDirectory = false,
      }) {
        final path = runWithOverrides(
          () => p.join(Cache.shorebirdPreviewsDirectory.path, app, name),
        );
        final artifact = isDirectory
            ? (Directory(path)..createSync(recursive: true))
            : (File(path)..createSync(recursive: true));
        File('$path${Cache.previewLastUsedSuffix}')
          ..createSync()
          ..setLastModifiedSync(now.subtract(age));
        return artifact;
      }

      List<String> prune() => withClock(
        Clock.fixed(now),
        () => runWithOverrides(() => cache.pruneUnusedPreviews()),
      );

      test('removes previews unused for longer than the max age', () {
        final stale = preview(
          'app',
          'ios_1.0.0_1.app',
          age: const Duration(days: 31),
          isDirectory: true,
        );
        final recent = preview(
          'app',
          'ios_1.0.1_2.app',
          age: const Duration(days: 29),
          isDirectory: true,
        );

        expect(prune(), equals([stale.path]));
        expect(stale.existsSync(), isFalse);
        expect(
          File('${stale.path}${Cache.previewLastUsedSuffix}').existsSync(),
          isFalse,
        );
        expect(recent.existsSync(), isTrue);
      });

      test('keeps only the most recently used previews across apps', () {
        final previews = [
          for (var i = 0; i <= Cache.maxCachedPreviews; i++)
            preview(
              'app-${i % 2}',
              'android_1.0.${i}_$i.aab',
              age: Duration(days: i),
            ),
        ];

        expect(prune(), equals([previews.last.path]));
        expect(
          previews.take(Cache.maxCachedPreviews).every((p) => p.existsSync()),
          isTrue,
        );
      });

      test(
        'leaves staged extractions outside the preview limit and age sweep',
        () {
          final stage = preview(
            'app',
            '${Cache.previewStagingPrefix}test',
            age: const Duration(days: 31),
            isDirectory: true,
          );
          final entries = [
            for (var i = 0; i < Cache.maxCachedPreviews; i++)
              preview(
                'app',
                'linux_1.0.${i}_$i.preview',
                age: Duration(days: i),
              ),
          ];

          expect(prune(), isEmpty);
          expect(stage.existsSync(), isTrue);
          expect(entries.every((entry) => entry.existsSync()), isTrue);
        },
      );

      test('counts artifacts that share a name as one preview', () {
        final aab = preview(
          'app',
          'android_1.0.0_1.aab',
          age: const Duration(days: 40),
        );
        // The .apks is rebuilt from the .aab on every run, so its use counts
        // for both.
        final apks = preview(
          'app',
          'android_1.0.0_1.apks',
          age: const Duration(days: 1),
        );

        expect(prune(), isEmpty);
        expect(aab.existsSync(), isTrue);
        expect(apks.existsSync(), isTrue);
      });

      test('does not group previews by the dots in their version', () {
        // Linux previews have no extension, so a naive one would be `.0_42`.
        final previews = [
          for (var i = 0; i <= Cache.maxCachedPreviews; i++)
            preview('app', 'linux_1.0.${i}_$i', age: Duration(days: i)),
        ];

        expect(prune(), equals([previews.last.path]));
      });

      test('ages a preview without a marker by its mtime', () {
        final artifact = runWithOverrides(
          () => File(
            p.join(
              Cache.shorebirdPreviewsDirectory.path,
              'app',
              'android_1.0.0_1.aab',
            ),
          ),
        )..createSync(recursive: true);
        final created = artifact.statSync().modified;

        expect(
          withClock(
            Clock.fixed(created.add(const Duration(days: 31))),
            () => runWithOverrides(() => cache.pruneUnusedPreviews()),
          ),
          equals([artifact.path]),
        );
      });

      test('removes orphaned markers and empty app directories', () {
        final kept = preview(
          'kept-app',
          'ios_1.0.0_1.app',
          age: Duration.zero,
          isDirectory: true,
        );
        final orphan = File(
          '${kept.parent.path}/ios_0.9.0_0.app${Cache.previewLastUsedSuffix}',
        )..createSync();
        final emptied = preview(
          'emptied-app',
          'ios_1.0.0_2.app',
          age: const Duration(days: 31),
          isDirectory: true,
        );

        prune();

        expect(orphan.existsSync(), isFalse);
        expect(kept.existsSync(), isTrue);
        expect(emptied.parent.existsSync(), isFalse);
      });

      test('preserves a stage created after the empty-directory check', () {
        final stale = preview(
          'app',
          'linux_1.0.0_1.preview',
          age: const Duration(days: 31),
          isDirectory: true,
        );
        final app = stale.parent;
        final root = app.parent;
        final stage = Directory(
          p.join(app.path, '${Cache.previewStagingPrefix}test'),
        );
        final appView = MockDirectory();
        when(() => appView.path).thenReturn(app.path);
        when(appView.listSync).thenAnswer((_) {
          final snapshot = app.listSync();
          if (snapshot.isEmpty) stage.createSync();
          return snapshot;
        });
        when(
          () => appView.deleteSync(recursive: any(named: 'recursive')),
        ).thenAnswer((invocation) {
          app.deleteSync(
            recursive: invocation.namedArguments[#recursive] as bool,
          );
        });
        final rootView = MockDirectory();
        when(() => rootView.path).thenReturn(root.path);
        when(rootView.existsSync).thenReturn(true);
        when(rootView.listSync).thenReturn([appView]);

        final io = IOOverrides.current!;
        final removed = IOOverrides.runZoned(
          prune,
          createDirectory: (path) =>
              path == root.path ? rootView : io.createDirectory(path),
        );

        expect(removed, [stale.path]);
        expect(stage.existsSync(), isTrue);
        verify(
          () => appView.deleteSync(recursive: any(named: 'recursive')),
        ).called(1);
      });

      test('ranks previews after a publisher releases the shared lock', () {
        final stale = preview(
          'app',
          'linux_1.0.0_1.preview',
          age: const Duration(days: 31),
          isDirectory: true,
        );
        final app = stale.parent;
        final lock = File(p.join(app.parent.path, '.shorebird-preview.lock'));
        final stamp = File('${stale.path}${Cache.previewLastUsedSuffix}');
        final replacement = Directory(
          p.join(app.path, '${Cache.previewStagingPrefix}test'),
        )..createSync();
        File(p.join(replacement.path, 'replacement')).createSync();
        final lockView = MockFile();
        final handle = _MockPreviewLock();
        when(() => lockView.openSync(mode: FileMode.append)).thenReturn(handle);
        when(() => handle.lockSync(FileLock.blockingExclusive)).thenAnswer((_) {
          // Publish while pruning waits to enter the critical section.
          stale.deleteSync(recursive: true);
          replacement.renameSync(stale.path);
          stamp.setLastModifiedSync(now);
        });

        final io = IOOverrides.current!;
        final removed = IOOverrides.runZoned(
          prune,
          createFile: (path) =>
              path == lock.path ? lockView : io.createFile(path),
        );

        expect(removed, isEmpty);
        expect(File(p.join(stale.path, 'replacement')).existsSync(), isTrue);
        verify(() => handle.lockSync(FileLock.blockingExclusive)).called(1);
      });

      test(
        'reaps stale staging entries without counting live ones against '
        'maxCachedPreviews',
        () {
          final stagingAppDirectory = runWithOverrides(
            () => Directory(
              p.join(Cache.shorebirdPreviewsDirectory.path, 'staging-app'),
            ),
          )..createSync(recursive: true);
          final staging = stagingAppDirectory.createTempSync(
            Cache.releaseArtifactDownloadPrefix,
          );
          final created = staging.statSync().modified;
          File(
            p.join(
              stagingAppDirectory.path,
              'ios_1.0.0_1.app${Cache.previewLastUsedSuffix}',
            ),
          ).createSync();

          final cachedPreviews = [
            for (var i = 0; i < Cache.maxCachedPreviews; i++)
              runWithOverrides(() {
                final path = p.join(
                  Cache.shorebirdPreviewsDirectory.path,
                  'app',
                  'android_1.0.${i}_$i.aab',
                );
                final file = File(path)..createSync(recursive: true);
                File('$path${Cache.previewLastUsedSuffix}')
                  ..createSync()
                  ..setLastModifiedSync(
                    created.subtract(Duration(minutes: i + 1)),
                  );
                return file;
              }),
          ];

          expect(
            withClock(
              Clock.fixed(created.add(const Duration(hours: 1))),
              () => runWithOverrides(() => cache.pruneUnusedPreviews()),
            ),
            isEmpty,
          );
          expect(staging.existsSync(), isTrue);
          expect(cachedPreviews.every((p) => p.existsSync()), isTrue);

          expect(
            withClock(
              Clock.fixed(created.add(const Duration(days: 2))),
              () => runWithOverrides(() => cache.pruneUnusedPreviews()),
            ),
            equals([staging.path]),
          );
          expect(staging.existsSync(), isFalse);
          expect(stagingAppDirectory.existsSync(), isFalse);
          expect(cachedPreviews.every((p) => p.existsSync()), isTrue);
        },
      );

      test('does nothing when no previews have been downloaded', () {
        expect(prune(), isEmpty);
      });
    });

    group('markPreviewUsed', () {
      test('records the use beside the artifact', () {
        final now = DateTime(2026, 10, 9);
        final directory = Directory.systemTemp.createTempSync();
        // The app's preview directory does not exist before its first
        // download.
        final path = p.join(directory.path, 'app-id', 'ios_1.0.0_1.app');

        withClock(
          Clock.fixed(now),
          () => runWithOverrides(() => cache.markPreviewUsed(path)),
        );

        expect(
          File('$path${Cache.previewLastUsedSuffix}').lastModifiedSync(),
          equals(now),
        );
      });
    });

    group('pruneUnusedArtifacts', () {
      const pinned = '1111111111111111111111111111111111111111';
      const stale = '3333333333333333333333333333333333333333';
      const recent = '4444444444444444444444444444444444444444';
      final now = DateTime(2026, 10, 9);

      Directory revisionDirectory(
        String artifact,
        String revision, {
        DateTime? lastUsed,
      }) {
        final directory = Directory(
          p.join(Cache.shorebirdArtifactsDirectory.path, artifact, revision),
        )..createSync(recursive: true);
        if (lastUsed != null) {
          File(p.join(directory.path, lastUsedStampName))
            ..createSync()
            ..setLastModifiedSync(lastUsed);
        }
        return directory;
      }

      List<String> prune() => withClock(
        Clock.fixed(now),
        () => runWithOverrides(() => cache.pruneUnusedArtifacts()),
      );

      setUp(() {
        when(() => shorebirdEnv.shorebirdEngineRevision).thenReturn(pinned);
      });

      test('removes engine revisions unused for longer than the max age', () {
        final old = now.subtract(const Duration(days: 31));
        final staleAotTools = runWithOverrides(
          () => revisionDirectory('aot-tools', stale, lastUsed: old),
        );
        final staleAnalyzeSnapshot = runWithOverrides(
          () => revisionDirectory(
            'analyze-snapshot-macos-arm64',
            stale,
            lastUsed: old,
          ),
        );
        final recentAotTools = runWithOverrides(
          () => revisionDirectory(
            'aot-tools',
            recent,
            lastUsed: now.subtract(const Duration(days: 29)),
          ),
        );

        expect(
          prune(),
          unorderedEquals([staleAotTools.path, staleAnalyzeSnapshot.path]),
        );
        expect(staleAotTools.existsSync(), isFalse);
        expect(staleAnalyzeSnapshot.existsSync(), isFalse);
        expect(recentAotTools.existsSync(), isTrue);
      });

      test('keeps the pinned engine revision and records its use', () {
        final directory = runWithOverrides(
          () => revisionDirectory(
            'aot-tools',
            pinned,
            lastUsed: now.subtract(const Duration(days: 365)),
          ),
        );

        expect(prune(), isEmpty);
        expect(directory.existsSync(), isTrue);
        expect(
          File(
            p.join(directory.path, lastUsedStampName),
          ).lastModifiedSync(),
          equals(now),
        );
      });

      test('never removes artifacts stored without a revision', () {
        final patch = runWithOverrides(
          () => File(
            p.join(Cache.shorebirdArtifactsDirectory.path, 'patch', 'patch'),
          ),
        )..createSync(recursive: true);

        expect(
          withClock(
            Clock.fixed(now.add(const Duration(days: 365))),
            () => runWithOverrides(() => cache.pruneUnusedArtifacts()),
          ),
          isEmpty,
        );
        expect(patch.existsSync(), isTrue);
      });

      test('does nothing when the pinned engine revision is unreadable', () {
        final directory = runWithOverrides(
          () => revisionDirectory(
            'aot-tools',
            stale,
            lastUsed: now.subtract(const Duration(days: 31)),
          ),
        );
        when(
          () => shorebirdEnv.shorebirdEngineRevision,
        ).thenThrow(
          const CacheCorruptedException('Could not read engine.version.'),
        );

        expect(prune(), isEmpty);
        expect(directory.existsSync(), isTrue);
      });

      test('does nothing when no artifacts have been downloaded', () {
        expect(prune(), isEmpty);
      });
    });

    group('updateAll', () {
      group('patch', () {
        group('fileName', () {
          group('when on Windows', () {
            setUp(() {
              setOperatingSystem(NativePlatform.windows);
            });

            test('has exe extension', () {
              final fileName = runWithOverrides(
                () => PatchArtifact(cache: cache, platform: platform).fileName,
              );
              expect(fileName, equals('patch.exe'));
            });
          });

          group('when not on Windows', () {
            setUp(() {
              setOperatingSystem(NativePlatform.linux);
            });

            test('does not have exe extension', () {
              final fileName = runWithOverrides(
                () => PatchArtifact(cache: cache, platform: platform).fileName,
              );
              expect(fileName, equals('patch'));
            });
          });
        });

        group('extractArtifact', () {
          test('deletes the downloaded zip after extracting it', () async {
            setOperatingSystem(NativePlatform.linux);
            File? downloadedZip;
            when(
              () => artifactManager.extractZip(
                zipFile: any(named: 'zipFile'),
                outputDirectory: any(named: 'outputDirectory'),
              ),
            ).thenAnswer((invocation) async {
              downloadedZip = invocation.namedArguments[#zipFile] as File;
              expect(downloadedZip!.existsSync(), isTrue);
            });
            final outputDirectory = Directory.systemTemp.createTempSync();
            addTearDown(() => outputDirectory.deleteSync(recursive: true));

            await runWithOverrides(
              () => PatchArtifact(cache: cache, platform: platform)
                  .extractArtifact(
                    http.ByteStream.fromBytes([1, 2, 3]),
                    outputDirectory.path,
                  ),
            );

            expect(downloadedZip, isNotNull);
            expect(downloadedZip!.parent.existsSync(), isFalse);
            expect(outputDirectory.existsSync(), isTrue);
          });
        });

        group('storageUrl', () {
          group('when on macOS', () {
            setUp(() {
              setOperatingSystem(NativePlatform.macOS);
            });

            test(
              'uses darwin-arm64 on Apple Silicon when the Flutter version '
              'satisfies the arm64 patch constraint',
              () async {
                when(() => mockAbi.current).thenReturn(Abi.macosArm64);
                when(
                  () => shorebirdFlutter.resolveFlutterVersion(any()),
                ).thenAnswer(
                  (_) async => arm64PatchSupportConstraint.minVersion,
                );
                final url = await runWithOverrides(
                  () => PatchArtifact(
                    cache: cache,
                    platform: platform,
                  ).storageUrl,
                );
                expect(url, contains('patch-darwin-arm64.zip'));
              },
            );

            test(
              'uses darwin-x64 on Apple Silicon when the Flutter version '
              'is below the arm64 patch constraint floor',
              () async {
                when(() => mockAbi.current).thenReturn(Abi.macosArm64);
                when(
                  () => shorebirdFlutter.resolveFlutterVersion(any()),
                ).thenAnswer((_) async => Version(3, 41, 6));
                final url = await runWithOverrides(
                  () => PatchArtifact(
                    cache: cache,
                    platform: platform,
                  ).storageUrl,
                );
                expect(url, contains('patch-darwin-x64.zip'));
              },
            );

            test('uses darwin-x64 on Intel', () async {
              when(() => mockAbi.current).thenReturn(Abi.macosX64);
              final url = await runWithOverrides(
                () =>
                    PatchArtifact(cache: cache, platform: platform).storageUrl,
              );
              expect(url, contains('patch-darwin-x64.zip'));
            });
          });

          group('when on Linux', () {
            setUp(() {
              setOperatingSystem(NativePlatform.linux);
            });

            test('uses linux-arm64 for the ARM64 host tool', () async {
              when(() => mockAbi.current).thenReturn(Abi.linuxArm64);
              final url = await runWithOverrides(
                () =>
                    PatchArtifact(cache: cache, platform: platform).storageUrl,
              );
              expect(url, contains('patch-linux-arm64.zip'));
            });

            test('uses linux-x64', () async {
              final url = await runWithOverrides(
                () =>
                    PatchArtifact(cache: cache, platform: platform).storageUrl,
              );
              expect(url, contains('patch-linux-x64.zip'));
            });
          });

          group('when on Windows', () {
            setUp(() {
              setOperatingSystem(NativePlatform.windows);
            });

            test('uses windows-arm64 for the ARM64 host tool', () async {
              when(() => mockAbi.current).thenReturn(Abi.windowsArm64);
              final url = await runWithOverrides(
                () =>
                    PatchArtifact(cache: cache, platform: platform).storageUrl,
              );
              expect(url, contains('patch-windows-arm64.zip'));
            });

            test('uses windows-x64', () async {
              final url = await runWithOverrides(
                () =>
                    PatchArtifact(cache: cache, platform: platform).storageUrl,
              );
              expect(url, contains('patch-windows-x64.zip'));
            });
          });
        });

        group('when an exception happens', () {
          test('throws CacheUpdateFailure', () async {
            const exception = SocketException('test');
            when(() => httpClient.send(any())).thenThrow(exception);
            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              throwsA(
                isA<CacheUpdateFailure>().having(
                  (e) => e.message,
                  'message',
                  contains('Failed to download patch: $exception'),
                ),
              ),
            );
          });

          test('retries and log', () async {
            const exception = SocketException('test');
            when(() => httpClient.send(any())).thenThrow(exception);

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              throwsA(isA<CacheUpdateFailure>()),
            );

            verify(
              () => logger.detail('Failed to update patch, retrying...'),
            ).called(Cache.maxUpdateAttempts - 1);
          });
        });

        test('throws CacheUpdateFailure if a non-200 is returned', () async {
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.notFound,
              reasonPhrase: 'Not Found',
            ),
          );
          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            throwsA(
              isA<CacheUpdateFailure>().having(
                (e) => e.message,
                'message',
                allOf(
                  contains('Failed to download patch from http://'),
                  contains(': 404 Not Found'),
                ),
              ),
            ),
          );
        });

        test('skips optional artifacts if a 404 is returned', () async {
          when(() => httpClient.send(any())).thenAnswer((invocation) async {
            final request =
                invocation.positionalArguments.first as http.BaseRequest;
            final fileName = p.basename(request.url.path);
            if (fileName.startsWith('aot-tools')) {
              return http.StreamedResponse(
                const Stream.empty(),
                HttpStatus.notFound,
                reasonPhrase: 'Not Found',
              );
            }
            return http.StreamedResponse(
              Stream.value(ZipEncoder().encode(Archive())),
              HttpStatus.ok,
            );
          });
          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );
          verify(
            () => logger.detail(
              '''[cache] optional artifact: "aot-tools.dill" was not found, skipping...''',
            ),
          ).called(1);
          verify(() => progress.cancel()).called(1);
        });

        test('fails the download progress when the request throws', () async {
          when(
            () => httpClient.send(any()),
          ).thenThrow(const SocketException('test'));

          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            throwsA(isA<CacheUpdateFailure>()),
          );
          verify(() => progress.fail()).called(greaterThanOrEqualTo(1));
        });

        test('logs a missing checksum only when there is none', () async {
          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );

          verifyNever(
            () => logger.detail(
              '''No checksum provided for bundletool.jar, skipping file corruption validation''',
            ),
          );
          verify(
            () => logger.detail(
              '''No checksum provided for patch, skipping file corruption validation''',
            ),
          ).called(greaterThanOrEqualTo(1));
        });

        test(
          'fails when making an executable artifact executable fails',
          () async {
            when(() => chmodProcess.exitCode).thenAnswer((_) async => 1);

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              throwsA(
                isA<CacheUpdateFailure>().having(
                  (e) => e.message,
                  'message',
                  contains('executable: chmod exited with code 1'),
                ),
              ),
            );
            // Retried, so the step fails once per attempt.
            verify(
              () => progress.fail('Failed to make patch executable'),
            ).called(Cache.maxUpdateAttempts);
            // No stamp means the next run downloads the artifact again.
            final patchArtifact = runWithOverrides(
              () => cache.getArtifactDirectory('patch'),
            );
            final stamps = patchArtifact.existsSync()
                ? patchArtifact
                      .listSync(recursive: true)
                      .where((entity) => entity.path.endsWith('.stamp'))
                : const <FileSystemEntity>[];
            expect(stamps, isEmpty);
          },
        );

        test('downloads correct artifacts', () async {
          final patchArtifactDirectory = runWithOverrides(
            () => cache.getArtifactDirectory('patch'),
          );
          expect(patchArtifactDirectory.existsSync(), isFalse);
          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );
          expect(patchArtifactDirectory.existsSync(), isTrue);
        });

        group('when extraction fails', () {
          setUp(() {
            when(
              () => artifactManager.extractZip(
                zipFile: any(named: 'zipFile'),
                outputDirectory: any(named: 'outputDirectory'),
              ),
            ).thenThrow(Exception('test'));
          });

          test('throws exception, logs failure', () async {
            await expectLater(
              () => runWithOverrides(() => cache.updateAll(Duration.zero)),
              throwsException,
            );
            verify(() => progress.fail()).called(Cache.maxUpdateAttempts);
          });
        });

        group('when checksum validation fails', () {
          setUp(() {
            when(
              () => checksumChecker.checkFile(any(), any()),
            ).thenReturn(false);
          });

          test('fails with the correct message', () async {
            await expectLater(
              () => runWithOverrides(
                () => cache.ensure('bundletool.jar', Duration.zero),
              ),
              throwsA(
                isA<CacheUpdateFailure>().having(
                  (e) => e.message,
                  'message',
                  contains(
                    'Failed to download bundletool.jar from '
                    '$defaultBundletoolUrl: checksum mismatch',
                  ),
                ),
              ),
            );

            verify(() => progress.fail()).called(Cache.maxUpdateAttempts);
          });
        });

        test('records the use of per-engine-revision artifacts', () async {
          const engineRevision = '5555555555555555555555555555555555555555';
          final now = DateTime(2026, 10, 9);
          when(
            () => shorebirdEnv.shorebirdEngineRevision,
          ).thenReturn(engineRevision);
          setOperatingSystem(NativePlatform.macOS);

          await withClock(
            Clock.fixed(now),
            () => runWithOverrides(() => cache.updateAll(Duration.zero)),
          );

          File stamp(String artifact) => File(
            p.join(
              runWithOverrides(() => cache.getArtifactDirectory(artifact)).path,
              engineRevision,
              lastUsedStampName,
            ),
          );
          expect(stamp('aot-tools').lastModifiedSync(), equals(now));
          expect(
            stamp('analyze-snapshot-macos-arm64').lastModifiedSync(),
            equals(now),
          );
          // Not stored per revision, so there is nothing to record.
          expect(
            File(
              p.join(
                runWithOverrides(
                  () => cache.getArtifactDirectory('patch'),
                ).path,
                lastUsedStampName,
              ),
            ).existsSync(),
            isFalse,
          );
        });

        group('when the Flutter checkout pins checksums', () {
          const mirrorUrl = 'https://mirror.example.com/shorebird';
          const perEngine = 'shorebird/$shorebirdEngineRevision';
          final served = ZipEncoder().encode(Archive());
          final servedSha256 = sha256.convert(served).toString();
          late File pinnedFile;

          void pin(Map<String, String> checksums) {
            pinnedFile.writeAsStringSync(
              [
                for (final MapEntry(key: path, value: hash)
                    in checksums.entries)
                  '$hash  $path',
              ].join('\n'),
            );
          }

          setUp(() {
            setOperatingSystem(NativePlatform.linux);
            pinnedFile = pinnedChecksumsFile(flutterDirectory)
              ..createSync(recursive: true);
            // Hash for real, except bundletool's built-in checksum, which
            // the bytes served here don't match.
            when(
              () => checksumChecker.checkFile(any(), any()),
            ).thenAnswer((invocation) {
              final [file as File, checksum as String] =
                  invocation.positionalArguments;
              return checksum == BundleToolArtifact.sha256 ||
                  ChecksumChecker().checkFile(file, checksum);
            });
          });

          test('checks each listed download before extracting it', () async {
            pin({
              '$perEngine/patch-linux-x64.zip': servedSha256,
              '$perEngine/aot-tools.dill': servedSha256,
            });

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              completes,
            );

            verify(
              () => checksumChecker.checkFile(any(), servedSha256),
            ).called(2);
            final aotTools = File(
              p.join(
                runWithOverrides(
                  () => cache.getArtifactDirectory('aot-tools'),
                ).path,
                shorebirdEngineRevision,
                'aot-tools.dill',
              ),
            );
            expect(aotTools.readAsBytesSync(), equals(served));
          });

          test('parses upper-case hex, binary markers, blank lines', () async {
            pinnedFile.writeAsStringSync(
              '\n${servedSha256.toUpperCase()} *$perEngine/aot-tools.dill\n',
            );

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              completes,
            );

            verify(
              () => checksumChecker.checkFile(any(), servedSha256),
            ).called(1);
          });

          test('looks paths up relative to a custom download URL', () async {
            platform = platform.copyWith(
              environment: {
                Cache.legacyAotToolsEnvironmentVariable: '1',
                'SHOREBIRD_ARTIFACT_BASE_URL': mirrorUrl,
              },
            );
            cache = runWithOverrides(Cache.new);
            pin({'$perEngine/aot-tools.dill': servedSha256});

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              completes,
            );

            verify(
              () => checksumChecker.checkFile(any(), servedSha256),
            ).called(1);
          });

          test('fails when a line is not a sha256sum line', () async {
            pinnedFile.writeAsStringSync(
              '$servedSha256  $perEngine/aot-tools.dill\n'
              'web  $perEngine/patch-linux-x64.zip\n',
            );

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              throwsA(
                isA<FormatException>().having(
                  (e) => e.message,
                  'message',
                  equals(
                    'Line 2 of ${pinnedFile.path} is not a sha256sum line',
                  ),
                ),
              ),
            );

            verifyNever(() => httpClient.send(any()));
            verify(() => progress.fail()).called(Cache.maxUpdateAttempts);
          });

          test('downloads a path the file does not list unchecked', () async {
            pin({'$perEngine/some-other-tool': servedSha256});

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              completes,
            );

            verifyNever(
              () => checksumChecker.checkFile(any(), servedSha256),
            );
          });

          test('leaves nothing behind when a download mismatches', () async {
            pin({'$perEngine/aot-tools.dill': '0' * 64});
            final systemTemp = Directory.systemTemp.createTempSync();
            final aotToolsDirectory = runWithOverrides(
              () => cache.getArtifactDirectory('aot-tools'),
            );

            await expectLater(
              IOOverrides.runZoned(
                () => runWithOverrides(() => cache.updateAll(Duration.zero)),
                getSystemTempDirectory: () => systemTemp,
              ),
              throwsA(isA<CacheUpdateFailure>()),
            );

            final aotTools = File(
              p.join(
                aotToolsDirectory.path,
                shorebirdEngineRevision,
                'aot-tools.dill',
              ),
            );
            expect(aotTools.existsSync(), isFalse);
            expect(File('${aotTools.path}.stamp').existsSync(), isFalse);
            expect(systemTemp.listSync(), isEmpty);
          });

          test('fails without extracting when a download mismatches', () async {
            final wrong = '0' * 64;
            pin({'$perEngine/patch-linux-x64.zip': wrong});

            await expectLater(
              runWithOverrides(() => cache.updateAll(Duration.zero)),
              throwsA(
                isA<CacheUpdateFailure>().having(
                  (e) => e.message,
                  'message',
                  equals(
                    'Failed to download patch from '
                    '${Cache.defaultArtifactBaseUrl}/$perEngine/patch-linux-x64.zip: '
                    'checksum mismatch. ${pinnedFile.path} pins '
                    '$perEngine/patch-linux-x64.zip to sha256 $wrong.',
                  ),
                ),
              ),
            );

            verifyNever(
              () => artifactManager.extractZip(
                zipFile: any(named: 'zipFile'),
                outputDirectory: any(named: 'outputDirectory'),
              ),
            );
            verify(() => progress.fail()).called(Cache.maxUpdateAttempts);
          });
        });

        test('pulls correct artifact for MacOS', () async {
          setOperatingSystem(NativePlatform.macOS);

          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );

          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>().map((r) => r.url).toList();

          String perEngine(String name) =>
              'http://localhost:8080/artifacts/shorebird/$shorebirdEngineRevision/$name';

          final expected = [
            perEngine('patch-darwin-x64.zip'),
            perEngine('aot-tools.dill'),
            perEngine('analyze-snapshot-macos-arm64'),
            perEngine('analyze-snapshot-macos-x64'),
          ].map(Uri.parse).toList();

          expect(requests, equals(expected));
        });

        for (final origin in [
          Cache.defaultArtifactBaseUrl,
          'https://download.shorebird.dev.evil.com',
          'http://download.shorebird.dev',
        ]) {
          test('does not send the download token to $origin', () async {
            when(() => flutterDownloadAccess.token).thenReturn('the-token');
            setOperatingSystem(NativePlatform.linux);
            platform = platform.copyWith(
              environment: {
                Cache.legacyAotToolsEnvironmentVariable: '1',
                'SHOREBIRD_ARTIFACT_BASE_URL': origin,
              },
            );
            cache = runWithOverrides(Cache.new);
            await runWithOverrides(() => cache.updateAll(Duration.zero));
            final requests = verify(
              () => httpClient.send(captureAny()),
            ).captured.cast<http.BaseRequest>();
            expect(requests, isNotEmpty);
            for (final request in requests) {
              expect(request.headers['authorization'], isNull);
            }
          });
        }

        test('sends the download token to the download host only', () async {
          when(() => flutterDownloadAccess.token).thenReturn('the-token');
          setOperatingSystem(NativePlatform.linux);
          platform = platform.copyWith(
            environment: {
              Cache.legacyAotToolsEnvironmentVariable: '1',
              'SHOREBIRD_ARTIFACT_BASE_URL': downloadTokenAudience,
            },
          );
          cache = runWithOverrides(Cache.new);
          await runWithOverrides(() => cache.updateAll(Duration.zero));
          await runWithOverrides(
            () => cache.ensure('bundletool.jar', Duration.zero),
          );

          final authorizations = {
            for (final request in verify(
              () => httpClient.send(captureAny()),
            ).captured.cast<http.BaseRequest>())
              request.url.host: request.headers['authorization'],
          };
          expect(authorizations, {
            'download.shorebird.dev': 'Bearer the-token',
            'github.com': null,
          });
        });

        test('pulls every artifact from the mirror when set', () async {
          setOperatingSystem(NativePlatform.linux);
          platform = platform.copyWith(
            environment: {
              Cache.legacyAotToolsEnvironmentVariable: '1',
              'SHOREBIRD_ARTIFACT_BASE_URL':
                  'https://mirror.example.com/shorebird',
            },
          );
          cache = runWithOverrides(Cache.new);
          when(
            () => shorebirdEnv.bundletoolUrl,
          ).thenReturn('https://mirror.example.com/bundletool.jar');

          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );

          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>().map((r) => r.url).toList();

          const perEngine =
              'https://mirror.example.com/shorebird/shorebird/$shorebirdEngineRevision';
          expect(
            requests,
            equals(
              [
                '$perEngine/patch-linux-x64.zip',
                '$perEngine/aot-tools.dill',
              ].map(Uri.parse).toList(),
            ),
          );
          clearInteractions(httpClient);
          await runWithOverrides(
            () => cache.ensure('bundletool.jar', Duration.zero),
          );
          expect(
            verify(
              () => httpClient.send(captureAny()),
            ).captured.cast<http.BaseRequest>().map((r) => r.url),
            equals([Uri.parse('https://mirror.example.com/bundletool.jar')]),
          );
        });

        test('pulls correct artifact for Windows', () async {
          setOperatingSystem(NativePlatform.windows);

          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );

          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>().map((r) => r.url).toList();

          String perEngine(String name) =>
              'http://localhost:8080/artifacts/shorebird/$shorebirdEngineRevision/$name';

          final expected = [
            perEngine('patch-windows-x64.zip'),
            perEngine('aot-tools.dill'),
          ].map(Uri.parse).toList();

          expect(requests, equals(expected));
        });

        test('does not download legacy aot-tools by default', () async {
          platform = platform.copyWith(environment: {});
          cache = runWithOverrides(Cache.new);
          await runWithOverrides(() => cache.updateAll(Duration.zero));
          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>();
          expect(
            requests.map((r) => r.url.path),
            isNot(contains(endsWith('aot-tools.dill'))),
          );
        });

        test('pulls legacy aot-tools only when explicitly enabled', () async {
          platform = platform.copyWith(
            environment: {
              Cache.legacyAotToolsEnvironmentVariable: 'true',
            },
          );
          cache = runWithOverrides(Cache.new);

          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );

          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>().map((r) => r.url).toList();

          String perEngine(String name) =>
              '${cache.artifactBaseUrl}/shorebird/$shorebirdEngineRevision/$name';

          expect(requests, contains(Uri.parse(perEngine('aot-tools.dill'))));
        });

        test('pulls correct artifact for Linux', () async {
          setOperatingSystem(NativePlatform.linux);

          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            completes,
          );

          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>().map((r) => r.url).toList();

          String perEngine(String name) =>
              'http://localhost:8080/artifacts/shorebird/$shorebirdEngineRevision/$name';

          final expected = [
            perEngine('patch-linux-x64.zip'),
            perEngine('aot-tools.dill'),
          ].map(Uri.parse).toList();

          // A Linux desktop release never downloads bundletool.
          expect(requests, equals(expected));
        });

        test('downloads bundletool only on demand', () async {
          setOperatingSystem(NativePlatform.linux);
          await runWithOverrides(() => cache.updateAll(Duration.zero));
          clearInteractions(httpClient);

          await expectLater(
            runWithOverrides(
              () => cache.ensure('bundletool.jar', Duration.zero),
            ),
            completes,
          );

          final requests = verify(
            () => httpClient.send(captureAny()),
          ).captured.cast<http.BaseRequest>().map((r) => r.url).toList();
          expect(requests, equals([Uri.parse(bundletoolUrl)]));
        });

        test('ensure rejects an unknown artifact', () {
          expect(
            () => runWithOverrides(() => cache.ensure('nope.jar')),
            throwsArgumentError,
          );
        });

        test('does not retry a definitive HTTP answer', () async {
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.forbidden,
              reasonPhrase: 'Forbidden',
            ),
          );
          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            throwsA(
              isA<CacheUpdateFailure>().having(
                (e) => e.retryable,
                'retryable',
                isFalse,
              ),
            ),
          );
          verify(() => httpClient.send(any())).called(1);
        });

        test('retries a transient gateway timeout up to the bound', () async {
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.gatewayTimeout,
              reasonPhrase: 'Gateway Time-out',
            ),
          );
          await expectLater(
            runWithOverrides(() => cache.updateAll(Duration.zero)),
            throwsA(
              isA<CacheUpdateFailure>().having(
                (e) => e.retryable,
                'retryable',
                isTrue,
              ),
            ),
          );
          verify(
            () => httpClient.send(any()),
          ).called(Cache.maxUpdateAttempts);
        });

        test('backs off for seconds by default, not milliseconds', () {
          expect(Cache.defaultRetryDelayFactor, const Duration(seconds: 1));
          expect(Cache.maxUpdateAttempts, greaterThanOrEqualTo(5));
        });
      });
    });
  });

  group(CachedArtifact, () {
    late Cache cache;
    late ChecksumChecker checksumChecker;
    late FlutterDownloadAccess flutterDownloadAccess;
    late http.Client httpClient;
    late ShorebirdLogger logger;
    late TestNativePlatform platform;
    late Progress progress;
    late ShorebirdEnv shorebirdEnv;
    late _TestCachedArtifact cachedArtifact;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        () => body(),
        values: {
          checksumCheckerRef.overrideWith(() => checksumChecker),
          flutterDownloadAccessRef.overrideWith(() => flutterDownloadAccess),
          httpClientRef.overrideWith(() => httpClient),
          loggerRef.overrideWith(() => logger),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
        },
      );
    }

    setUpAll(() {
      registerFallbackValue(FakeBaseRequest());
      registerFallbackValue(File(''));
    });

    setUp(() {
      cache = MockCache();
      checksumChecker = MockChecksumChecker();
      flutterDownloadAccess = MockFlutterDownloadAccess();
      httpClient = MockHttpClient();
      logger = MockShorebirdLogger();
      platform = TestNativePlatform();
      progress = MockProgress();
      shorebirdEnv = MockShorebirdEnv();

      when(() => shorebirdEnv.downloadUrl).thenReturn(defaultDownloadUrl);

      when(() => httpClient.send(any())).thenAnswer(
        (_) async =>
            http.StreamedResponse(const Stream.empty(), HttpStatus.notFound),
      );

      when(() => logger.progress(any())).thenReturn(progress);

      cachedArtifact = _TestCachedArtifact(cache: cache, platform: platform);
    });

    group('isValid', () {
      group('when the artifact file does not exist', () {
        test('returns false', () async {
          expect(await runWithOverrides(cachedArtifact.isValid), isFalse);
        });
      });

      group('when the artifact file exists', () {
        setUp(() {
          cachedArtifact.file.createSync(recursive: true);
        });

        group('when the stamp file does not exist', () {
          test('returns false', () async {
            expect(await runWithOverrides(cachedArtifact.isValid), isFalse);
          });
        });

        group('when the stamp file exists', () {
          setUp(() {
            cachedArtifact.stampFile.createSync();
          });

          group('when there is no expected checksum', () {
            setUp(() {
              cachedArtifact.checksumOverride = null;
            });

            test('returns true', () async {
              expect(await runWithOverrides(cachedArtifact.isValid), isTrue);
            });
          });

          group('when there is an expected checksum', () {
            setUp(() {
              cachedArtifact.checksumOverride = 'some-checksum';
            });

            group('when the checksum matches', () {
              setUp(() {
                when(
                  () => checksumChecker.checkFile(any(), any()),
                ).thenReturn(true);
              });

              test('returns true', () async {
                expect(await runWithOverrides(cachedArtifact.isValid), isTrue);
              });
            });

            group('when the checksum does not match', () {
              setUp(() {
                when(
                  () => checksumChecker.checkFile(any(), any()),
                ).thenReturn(false);
              });

              test('returns false', () async {
                expect(await runWithOverrides(cachedArtifact.isValid), isFalse);
              });
            });
          });
        });
      });
    });

    group('update', () {
      group('when artifact exists on disk', () {
        setUp(() {
          cachedArtifact.file.createSync(recursive: true);
          cachedArtifact.stampFile.createSync(recursive: true);
        });

        test(
          'deletes existing artifact and stamp file before updating',
          () async {
            expect(cachedArtifact.file.existsSync(), isTrue);
            expect(cachedArtifact.stampFile.existsSync(), isTrue);

            // This will fail due to the mock http client returning a 404.
            await expectLater(
              () => runWithOverrides(cachedArtifact.update),
              throwsException,
            );

            expect(cachedArtifact.file.existsSync(), isFalse);
            expect(cachedArtifact.stampFile.existsSync(), isFalse);
          },
        );
      });

      test(
        'refuses HTTPS to HTTP downgrade redirect without retrying',
        () async {
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.found,
              headers: {
                HttpHeaders.locationHeader: 'http://insecure.example/tool.exe',
              },
            ),
          );

          await expectLater(
            runWithOverrides(cachedArtifact.update),
            throwsA(
              isA<CacheUpdateFailure>()
                  .having((e) => e.retryable, 'retryable', isFalse)
                  .having(
                    (e) => e.message,
                    'message',
                    contains('refused insecure redirect'),
                  ),
            ),
          );
          expect(cachedArtifact.file.existsSync(), isFalse);
          expect(cachedArtifact.stampFile.existsSync(), isFalse);
        },
      );

      test(
        'cleans up staged files when checksum verification fails',
        () async {
          cachedArtifact.checksumOverride = '0' * 64;
          when(() => checksumChecker.checkFile(any(), any())).thenReturn(false);
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              Stream.value([1, 2, 3]),
              HttpStatus.ok,
            ),
          );

          await expectLater(
            runWithOverrides(cachedArtifact.update),
            throwsA(
              isA<CacheUpdateFailure>().having(
                (e) => e.message,
                'message',
                contains('checksum mismatch'),
              ),
            ),
          );
          expect(cachedArtifact.file.existsSync(), isFalse);
          expect(cachedArtifact.stampFile.existsSync(), isFalse);
          expect(cachedArtifact.file.parent.listSync(), isEmpty);
        },
      );

      test('isValid returns false when artifact path is a symlink', () async {
        final target = File(p.join(cachedArtifact.file.parent.path, 'real'))
          ..writeAsStringSync('data');
        Link(cachedArtifact.file.path).createSync(target.path);
        cachedArtifact.stampFile.createSync();

        expect(await runWithOverrides(cachedArtifact.isValid), isFalse);
      });
    });
  });
}

class _TestCachedArtifact extends CachedArtifact {
  _TestCachedArtifact({required super.cache, required super.platform});

  String? checksumOverride;

  @override
  String? get checksum => checksumOverride;

  final Directory _location = Directory.systemTemp.createTempSync();

  @override
  bool get isExecutable => throw UnimplementedError();

  @override
  String get fileName => 'test_artifact.exe';

  @override
  File get file => File(p.join(_location.path, fileName));

  @override
  Future<String> get storageUrl async =>
      'https://example.com/test_artifact.exe';
}
