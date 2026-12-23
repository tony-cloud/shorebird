import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';

import 'fakes.dart';
import 'helpers.dart';
import 'mocks.dart';

void main() {
  useTempWorkingDirectory();
  group(ArtifactManager, () {
    late ArtifactManager artifactManager;
    late Cache cache;
    late Directory cacheArtifactDirectory;
    late http.Client httpClient;
    late http.Client storageClient;
    late Directory projectRoot;
    late PatchExecutable patchExecutable;
    late ShorebirdLogger logger;
    late ShorebirdEnv shorebirdEnv;
    late ShorebirdProcess shorebirdProcess;
    late LocalAbi abi;

    R runWithOverrides<R>(R Function() body) {
      return runScoped(
        body,
        values: {
          abiRef.overrideWith(() => abi),
          cacheRef.overrideWith(() => cache),
          httpClientRef.overrideWith(() => httpClient),
          loggerRef.overrideWith(() => logger),
          patchExecutableRef.overrideWith(() => patchExecutable),
          processRef.overrideWith(() => shorebirdProcess),
          shorebirdEnvRef.overrideWith(() => shorebirdEnv),
        },
      );
    }

    setUpAll(() {
      registerFallbackValue(FakeBaseRequest());
    });

    setUp(() {
      abi = MockAbi();
      when(() => abi.current).thenReturn(Abi.windowsX64);
      cacheArtifactDirectory = Directory.systemTemp.createTempSync();
      cache = MockCache();
      httpClient = MockHttpClient();
      storageClient = MockHttpClient();
      logger = MockShorebirdLogger();
      projectRoot = Directory.systemTemp.createTempSync();
      shorebirdProcess = MockShorebirdProcess();
      shorebirdEnv = MockShorebirdEnv();
      when(
        () => shorebirdEnv.flutterDirectory,
      ).thenReturn(Directory.systemTemp.createTempSync());

      when(
        () => cache.getArtifactDirectory(any()),
      ).thenReturn(cacheArtifactDirectory);
      when(() => cache.updateAll()).thenAnswer((_) async {});

      when(() => httpClient.send(any())).thenAnswer(
        (_) async => http.StreamedResponse(const Stream.empty(), HttpStatus.ok),
      );

      when(
        () => shorebirdEnv.getShorebirdProjectRoot(),
      ).thenReturn(projectRoot);

      artifactManager = ArtifactManager(
        createPresignedArtifactClient: () => storageClient,
      );

      patchExecutable = MockPatchExecutable();
      when(
        () => patchExecutable.run(
          releaseArtifactPath: any(named: 'releaseArtifactPath'),
          patchArtifactPath: any(named: 'patchArtifactPath'),
          diffPath: any(named: 'diffPath'),
        ),
      ).thenAnswer((_) async {});
    });

    group('createDiff', () {
      late File releaseArtifactFile;
      late File patchArtifactFile;

      setUp(() {
        final tmpDir = Directory.systemTemp.createTempSync();
        releaseArtifactFile = File(p.join(tmpDir.path, 'release_artifact'))
          ..createSync(recursive: true);
        patchArtifactFile = File(p.join(tmpDir.path, 'patch_artifact'))
          ..createSync(recursive: true);
      });

      test('throws error when release artifact file does not exist', () async {
        await expectLater(
          () => runWithOverrides(
            () async => artifactManager.createDiff(
              releaseArtifactPath: 'not/a/real/file',
              patchArtifactPath: patchArtifactFile.path,
            ),
          ),
          throwsA(
            isA<FileSystemException>()
                .having(
                  (e) => e.message,
                  'message',
                  'Release artifact does not exist',
                )
                .having((e) => e.path, 'path', 'not/a/real/file'),
          ),
        );
      });

      test('throws error when patch artifact file does not exist', () async {
        await expectLater(
          () => runWithOverrides(
            () async => artifactManager.createDiff(
              releaseArtifactPath: releaseArtifactFile.path,
              patchArtifactPath: 'not/a/real/file',
            ),
          ),
          throwsA(
            isA<FileSystemException>()
                .having(
                  (e) => e.message,
                  'message',
                  'Patch artifact does not exist',
                )
                .having((e) => e.path, 'path', 'not/a/real/file'),
          ),
        );
      });

      test('throws error when creating diff fails', () async {
        when(
          () => patchExecutable.run(
            releaseArtifactPath: releaseArtifactFile.path,
            patchArtifactPath: patchArtifactFile.path,
            diffPath: any(named: 'diffPath'),
          ),
        ).thenThrow(PatchFailedException('error'));

        await expectLater(
          () => runWithOverrides(
            () async => artifactManager.createDiff(
              releaseArtifactPath: releaseArtifactFile.path,
              patchArtifactPath: patchArtifactFile.path,
            ),
          ),
          throwsA(
            isA<Exception>().having((e) => e.toString(), 'exception', 'error'),
          ),
        );
      });

      test('returns diff path when creating diff succeeds', () async {
        final diffPath = await runWithOverrides(
          () => artifactManager.createDiff(
            releaseArtifactPath: releaseArtifactFile.path,
            patchArtifactPath: patchArtifactFile.path,
          ),
        );

        expect(diffPath, endsWith('diff.patch'));
        verify(
          () => patchExecutable.run(
            releaseArtifactPath: releaseArtifactFile.path,
            patchArtifactPath: patchArtifactFile.path,
            diffPath: any(named: 'diffPath', that: endsWith('diff.patch')),
          ),
        ).called(1);
      });
    });

    group('downloadFile', () {
      test('throws exception when file download fails', () async {
        const error = 'Not Found';
        when(() => httpClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(
            const Stream.empty(),
            HttpStatus.notFound,
            reasonPhrase: error,
          ),
        );

        await expectLater(
          () => runWithOverrides(
            () async =>
                artifactManager.downloadFile(Uri.parse('https://example.com')),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'exception',
              'Exception: Failed to download file: 404 $error',
            ),
          ),
        );
      });

      test('returns path to file when download succeeds', () async {
        final result = await runWithOverrides(
          () async =>
              artifactManager.downloadFile(Uri.parse('https://example.com')),
        );

        expect(result.path, endsWith('artifact'));
      });

      test(
        'enforces custom byte cap on streamed downloads without Content-Length',
        () async {
          artifactManager = ArtifactManager(
            createPresignedArtifactClient: () => storageClient,
            maxReleaseArtifactBytes: 8,
          );
          final tempDir = createSystemTemp();
          final outputPath = p.join(tempDir.path, 'oversized.bin');
          var cancelled = false;
          final body = StreamController<List<int>>(
            onCancel: () {
              cancelled = true;
            },
          )
            ..add([1, 2, 3, 4, 5])
            ..add([6, 7, 8, 9]);
          addTearDown(body.close);
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(body.stream, HttpStatus.ok),
          );

          await expectLater(
            runWithOverrides(
              () => artifactManager.downloadFile(
                Uri.parse('https://example.com/file'),
                outputPath: outputPath,
              ),
            ),
            throwsA(
              isA<Exception>().having(
                (e) => e.toString(),
                'message',
                contains('exceeded maximum allowed size'),
              ),
            ),
          );
          expect(cancelled, isTrue);
          expect(File(outputPath).existsSync(), isFalse);
          expect(tempDir.listSync(), isEmpty);
        },
      );
    });

    group('downloadFileWithProgress', () {
      group('with progress update', () {
        group('when response contentLength is null', () {
          setUp(() {
            when(() => httpClient.send(any())).thenAnswer(
              (_) async => http.StreamedResponse(
                Stream.fromIterable([
                  [1],
                  [2],
                  [3],
                ]),
                HttpStatus.ok,
              ),
            );
          });

          test('does not add to stream', () async {
            final download = await runWithOverrides(
              () => artifactManager.startFileDownload(
                Uri.parse('https://example.com'),
              ),
            );

            expect(await download.progress.toList(), isEmpty);
          });
        });

        group('when response contentLength is not null', () {
          setUp(() {
            when(() => httpClient.send(any())).thenAnswer(
              (_) async => http.StreamedResponse(
                Stream.fromIterable([
                  [1],
                  [2],
                  [3],
                ]),
                HttpStatus.ok,
                contentLength: 3,
              ),
            );
          });

          test('calls onProgress with correct percentage', () async {
            final download = await runWithOverrides(
              () => artifactManager.startFileDownload(
                Uri.parse('https://example.com'),
              ),
            );

            expect(download.progress, emitsInOrder([1 / 3, 2 / 3, 3 / 3]));
          });

          test('uses outputPath when specified', () async {
            final tempDir = Directory.systemTemp.createTempSync();
            final outputPath = p.join(tempDir.path, 'output-file.txt');
            final download = await runWithOverrides(
              () => artifactManager.startFileDownload(
                Uri.parse('https://example.com'),
                outputPath: outputPath,
              ),
            );
            final file = await download.file;
            expect(file.path, equals(outputPath));
            expect(file.lengthSync(), equals(3));
          });
        });
      });
    });

    group('downloadWithProgressUpdates', () {
      late Progress progress;

      setUp(() {
        progress = MockProgress();
        when(() => logger.progress(any())).thenReturn(progress);
      });

      group('when download fails', () {
        setUp(() {
          const error = 'Not Found';
          when(() => httpClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.notFound,
              reasonPhrase: error,
            ),
          );
        });

        test('progress fails with error message', () async {
          await expectLater(
            runWithOverrides(
              () => artifactManager.downloadWithProgressUpdates(
                Uri.parse('https://example.com'),
                message: 'hello',
              ),
            ),
            throwsA(
              isA<Exception>().having(
                (e) => e.toString(),
                'exception',
                'Exception: Failed to download file: 404 Not Found',
              ),
            ),
          );

          verify(
            () => progress.fail(
              '''hello failed: Exception: Failed to download file: 404 Not Found''',
            ),
          ).called(1);
        });
      });

      group('when download succeeds', () {
        late StreamController<double> progressController;
        late Completer<File> fileCompleter;
        late List<String> updates;

        setUp(() {
          progressController = StreamController<double>();
          fileCompleter = Completer<File>();
          artifactManager = _TestArtifactManager(
            FileDownload(
              file: fileCompleter.future,
              progress: progressController.stream,
            ),
          );
          updates = [];
          when(() => progress.update(any())).thenAnswer((invocation) {
            updates.add(invocation.positionalArguments.first as String);
          });
        });

        // Polling beats sleeping for a fixed span: a loaded machine only makes
        // the test wait longer, where a fixed sleep lets two events collapse
        // into one throttle window and drops an expected update.
        Future<void> waitForUpdates(int count) async {
          final deadline = DateTime.now().add(const Duration(seconds: 10));
          while (updates.length < count) {
            if (DateTime.now().isAfter(deadline)) {
              fail('timed out waiting for $count updates, saw $updates');
            }
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        }

        test(
          'emits the leading progress update and throttles the rest',
          () async {
            final downloadedFile = File(p.join(projectRoot.path, 'artifact'));
            final download = runWithOverrides(
              () => artifactManager.downloadWithProgressUpdates(
                Uri.parse('https://example.com'),
                message: 'hello',
                throttleDuration: const Duration(milliseconds: 50),
              ),
            );

            // Opens the throttle window, so it goes straight through.
            progressController.add(0.2);
            await waitForUpdates(1);

            // Both land inside that window and only the last survives it.
            // Stream events arrive as microtasks, which the throttle's timer
            // can never preempt, so 0.4 is dropped however loaded the machine
            // is.
            progressController
              ..add(0.4)
              ..add(0.6);
            await waitForUpdates(2);

            progressController.add(1);
            await waitForUpdates(3);

            expect(updates, ['hello (20%)', 'hello (60%)', 'hello (100%)']);

            fileCompleter.complete(downloadedFile);
            expect(await download, downloadedFile);
            verify(() => progress.complete('hello (100%)')).called(1);

            await progressController.close();
          },
        );
      });

      test('uses outputPath when specified', () async {
        when(() => httpClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(
            Stream.fromIterable([
              [1],
            ]),
            HttpStatus.ok,
            contentLength: 1,
          ),
        );
        final tempDir = Directory.systemTemp.createTempSync();
        final outputPath = p.join(tempDir.path, 'output-file.txt');
        final file = await runWithOverrides(
          () => artifactManager.downloadWithProgressUpdates(
            Uri.parse('https://example.com'),
            message: 'Downloading',
            outputPath: outputPath,
          ),
        );
        expect(file.path, equals(outputPath));
        expect(file.lengthSync(), equals(1));
      });
    });

    group('downloadPresignedArtifact', () {
      const url =
          'https://storage.example:8443/object?signature=secret%2Fvalue';
      const maxArtifactSize = 2 << 30;
      const sizeMismatch =
          'Artifact download size differs from the release record.';
      late Directory downloadDirectory;
      late File output;
      late Progress progress;

      setUp(() {
        downloadDirectory = createSystemTemp();
        output = File(p.join(downloadDirectory.path, 'output'));
        progress = MockProgress();
        when(() => logger.progress(any())).thenReturn(progress);
      });

      Future<File> download(String url, {int expectedSize = 3}) =>
          runWithOverrides(
            () => artifactManager.downloadPresignedArtifact(
              url,
              expectedSize: expectedSize,
              outputPath: output.path,
              message: 'Downloading',
            ),
          );

      for (final invalid in {
        'relative': '//storage.example/object?signature=secret',
        'cleartext': 'http://storage.example/object?signature=secret',
        'file URL': 'file:///artifact?signature=secret',
        'no host': 'https:///object?signature=secret',
        'user info': 'https://user@storage.example/object?signature=secret',
        'empty user info': 'https://@storage.example/object?signature=secret',
        'empty port': 'https://storage.example:/object?signature=secret',
        'zero port': 'https://storage.example:0/object?signature=secret',
        'large port': 'https://storage.example:65536/object?signature=secret',
        'malformed port': 'https://storage.example:bad/object?signature=secret',
        'malformed host': 'https://[abc]/object?signature=secret',
        'fragment': 'https://storage.example/object?signature=secret#',
        'whitespace': 'https://storage.example/object?signature=secret ',
        'invalid escape': 'https://storage.example/object?signature=secret%ZZ',
        'backslash': r'https://storage.example\object?signature=secret',
      }.entries) {
        test('refuses ${invalid.key} before sending a request', () async {
          await expectLater(
            download(invalid.value),
            throwsA(
              isA<FormatException>()
                  .having((error) => error.source, 'source', isNull)
                  .having(
                    (error) => error.toString(),
                    'text',
                    isNot(contains('secret')),
                  ),
            ),
          );
          verifyNever(() => storageClient.send(any()));
          verifyNever(() => httpClient.send(any()));
          verify(
            () => progress.fail(any(that: isNot(contains('secret')))),
          ).called(1);
          expect(output.existsSync(), isFalse);
        });
      }

      test('rejects out-of-range artifact sizes before sending', () async {
        for (final size in [-1, 0, maxArtifactSize + 1]) {
          await expectLater(
            download(url, expectedSize: size),
            throwsA(isA<FormatException>()),
          );
        }
        verifyNever(() => storageClient.send(any()));
        expect(downloadDirectory.listSync(), isEmpty);
      });

      test('allows metadata at the server size limit', () async {
        when(() => storageClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(
            const Stream.empty(),
            HttpStatus.notFound,
          ),
        );
        await expectLater(
          download(url, expectedSize: maxArtifactSize),
          throwsA(
            isA<Exception>().having(
              (error) => error.toString(),
              'message',
              'Artifact download failed (HTTP 404).',
            ),
          ),
        );
        verify(() => storageClient.send(any())).called(1);
        expect(downloadDirectory.listSync(), isEmpty);
      });

      final throwsSizeMismatch = throwsA(
        isA<Exception>().having(
          (error) => error.toString(),
          'message',
          sizeMismatch,
        ),
      );

      test(
        'cancels a mismatched Content-Length before staging a file',
        () async {
          List<FileSystemEntity>? stagedAtCancellation;
          final body = StreamController<List<int>>(
            onCancel: () {
              stagedAtCancellation = downloadDirectory.listSync();
            },
          );
          addTearDown(body.close);
          when(() => storageClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              body.stream,
              HttpStatus.ok,
              contentLength: 4,
            ),
          );

          await expectLater(download(url), throwsSizeMismatch);
          expect(stagedAtCancellation, isEmpty);
          expect(downloadDirectory.listSync(), isEmpty);
        },
      );

      test('cancels a chunked response on the first oversized chunk', () async {
        var cancelled = false;
        final body =
            StreamController<List<int>>(
                onCancel: () {
                  cancelled = true;
                },
              )
              ..add([1, 2])
              ..add([3, 4]);
        addTearDown(body.close);
        when(() => storageClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(body.stream, HttpStatus.ok),
        );

        await expectLater(download(url), throwsSizeMismatch);
        expect(cancelled, isTrue);
        expect(downloadDirectory.listSync(), isEmpty);
      });

      test('rejects a short body without leaving a file', () async {
        when(() => storageClient.send(any())).thenAnswer(
          (_) async =>
              http.StreamedResponse(Stream.value([1, 2]), HttpStatus.ok),
        );

        await expectLater(download(url), throwsSizeMismatch);
        expect(downloadDirectory.listSync(), isEmpty);
      });

      test('writes bytes using only the anonymous storage client', () async {
        when(() => storageClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(
            Stream.fromIterable([
              [1, 2],
              [3],
            ]),
            HttpStatus.ok,
            contentLength: 3,
          ),
        );

        final downloaded = await download(url);
        expect(downloaded.path, output.path);
        expect(downloaded.readAsBytesSync(), [1, 2, 3]);
        final request =
            verify(
                  () => storageClient.send(captureAny()),
                ).captured.single
                as http.BaseRequest;
        expect(request.method, 'GET');
        expect(request.url.toString(), url);
        expect(request.followRedirects, isFalse);
        expect(request.headers, {HttpHeaders.acceptEncodingHeader: 'identity'});
        verify(() => storageClient.close()).called(1);
        verifyNever(() => httpClient.send(any()));
        verifyNever(() => logger.detail(any()));
        verify(() => progress.complete('Downloading (100%)')).called(1);
      });

      test(
        'refuses redirects without logging the URL or response text',
        () async {
          var cancelled = false;
          final body = StreamController<List<int>>(
            onCancel: () {
              cancelled = true;
            },
          );
          addTearDown(body.close);
          when(() => storageClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              body.stream,
              HttpStatus.found,
              headers: {
                HttpHeaders.locationHeader: 'https://other.example/secret',
              },
              reasonPhrase: 'response secret',
              isRedirect: true,
            ),
          );

          await expectLater(
            download(url),
            throwsA(
              isA<Exception>().having(
                (error) => error.toString(),
                'text',
                'Artifact download failed (HTTP 302).',
              ),
            ),
          );
          final request =
              verify(
                    () => storageClient.send(captureAny()),
                  ).captured.single
                  as http.BaseRequest;
          expect(request.followRedirects, isFalse);
          expect(cancelled, isTrue);
          expect(output.existsSync(), isFalse);
          verifyNever(() => logger.detail(any()));
          verify(
            () => progress.fail(
              'Downloading failed: Artifact download failed (HTTP 302).',
            ),
          ).called(1);
        },
      );

      test('retries a server error against the original URL', () async {
        var requests = 0;
        when(() => storageClient.send(any())).thenAnswer((_) async {
          if (requests++ == 0) {
            return http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.serviceUnavailable,
            );
          }
          return http.StreamedResponse(Stream.value([1, 2, 3]), HttpStatus.ok);
        });

        expect((await download(url)).readAsBytesSync(), [1, 2, 3]);
        final captured = verify(
          () => storageClient.send(captureAny()),
        ).captured;
        expect(captured, hasLength(2));
        for (final request in captured.cast<http.BaseRequest>()) {
          expect(request.url.toString(), url);
          expect(request.followRedirects, isFalse);
        }
        verify(() => storageClient.close()).called(1);
      });

      test('discards a partial download and sanitizes stream errors', () async {
        output.writeAsBytesSync([9]);
        when(() => storageClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(
            Stream<List<int>>.multi((controller) {
              controller
                ..add([1, 2])
                ..addError(
                  http.ClientException('private response', Uri.parse(url)),
                );
              unawaited(controller.close());
            }),
            HttpStatus.ok,
          ),
        );

        await expectLater(
          download(url),
          throwsA(
            isA<Exception>().having(
              (error) => error.toString(),
              'text',
              'Artifact download failed.',
            ),
          ),
        );
        expect(output.readAsBytesSync(), [9]);
        expect(downloadDirectory.listSync().map((file) => file.path), [
          output.path,
        ]);
        verify(
          () => progress.fail('Downloading failed: Artifact download failed.'),
        ).called(1);
      });

      test(
        'enforces custom cap for streamed presigned download without '
        'Content-Length',
        () async {
          artifactManager = ArtifactManager(
            createPresignedArtifactClient: () => storageClient,
            maxReleaseArtifactBytes: 8,
          );
          await expectLater(
            download(url, expectedSize: 9),
            throwsA(isA<FormatException>()),
          );
          verifyNever(() => storageClient.send(any()));

          var cancelled = false;
          final body = StreamController<List<int>>(
            onCancel: () {
              cancelled = true;
            },
          )
            ..add([1, 2, 3, 4, 5])
            ..add([6, 7, 8, 9]);
          addTearDown(body.close);
          when(() => storageClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(body.stream, HttpStatus.ok),
          );

          await expectLater(download(url, expectedSize: 8), throwsSizeMismatch);
          expect(cancelled, isTrue);
          expect(output.existsSync(), isFalse);
          expect(downloadDirectory.listSync(), isEmpty);
        },
      );

      test(
        'refuses HTTPS to HTTP downgrade redirect without leaking location',
        () async {
          var cancelled = false;
          final body = StreamController<List<int>>(
            onCancel: () {
              cancelled = true;
            },
          );
          addTearDown(body.close);
          when(() => storageClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              body.stream,
              HttpStatus.movedPermanently,
              headers: {
                HttpHeaders.locationHeader:
                    'http://insecure.example/object?token=leaked-secret',
              },
              isRedirect: true,
            ),
          );

          await expectLater(
            download(url),
            throwsA(
              isA<Exception>().having(
                (error) => error.toString(),
                'text',
                allOf(
                  equals('Artifact download failed (HTTP 301).'),
                  isNot(contains('insecure.example')),
                  isNot(contains('leaked-secret')),
                ),
              ),
            ),
          );
          expect(cancelled, isTrue);
          expect(output.existsSync(), isFalse);
          expect(downloadDirectory.listSync(), isEmpty);
        },
      );

      test('refuses bare dot hosts before sending a request', () async {
        for (final host in ['.', '..']) {
          await expectLater(
            download('https://$host/object?signature=secret'),
            throwsA(isA<FormatException>()),
          );
        }
        verifyNever(() => storageClient.send(any()));
      });

      test('aborts a stalled response and cleans up its output', () async {
        artifactManager = ArtifactManager(
          createPresignedArtifactClient: () => storageClient,
          presignedArtifactTimeout: const Duration(milliseconds: 100),
        );
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () {
            cancelled = true;
          },
        );
        when(() => storageClient.send(any())).thenAnswer((invocation) async {
          final request =
              invocation.positionalArguments.single as http.Abortable;
          body.add([1, 2]);
          unawaited(
            request.abortTrigger!.then((_) {
              body.addError(http.RequestAbortedException(Uri.parse(url)));
              return body.close();
            }),
          );
          return http.StreamedResponse(body.stream, HttpStatus.ok);
        });

        await expectLater(
          download(url),
          throwsA(
            isA<Exception>().having(
              (error) => error.toString(),
              'text',
              'Artifact download timed out.',
            ),
          ),
        );
        expect(cancelled, isTrue);
        expect(downloadDirectory.listSync(), isEmpty);
        verify(() => storageClient.close()).called(1);
      });
    });

    group('downloadReleaseArtifact', () {
      const content = [1, 2, 3];
      final contentHash = sha256.convert(content).toString();
      late Directory shorebirdRoot;
      late Progress progress;
      late int requests;

      ReleaseArtifact artifactWithHash(String hash, {int? size}) =>
          ReleaseArtifact(
            id: 7,
            releaseId: 1,
            arch: 'aarch64',
            platform: ReleasePlatform.android,
            hash: hash,
            size: size ?? content.length,
            url: 'https://example.com/artifact',
            canSideload: true,
          );

      Directory releaseArtifactsDirectory() =>
          runWithOverrides(() => Cache.shorebirdReleaseArtifactsDirectory);

      Future<File> download(ReleaseArtifact artifact) => runWithOverrides(
        () => artifactManager.downloadReleaseArtifact(
          artifact,
          message: 'Downloading',
        ),
      );

      setUp(() {
        shorebirdRoot = createSystemTemp();
        when(() => shorebirdEnv.shorebirdRoot).thenReturn(shorebirdRoot);
        progress = MockProgress();
        when(() => logger.progress(any())).thenReturn(progress);
        requests = 0;
        when(() => storageClient.send(any())).thenAnswer((_) async {
          requests++;
          return http.StreamedResponse(
            Stream.value(content),
            HttpStatus.ok,
            contentLength: content.length,
          );
        });
      });

      test('downloads once and reuses the cached copy', () async {
        final artifact = artifactWithHash(contentHash);
        final first = await download(artifact);
        final second = await download(artifact);

        expect(requests, equals(1));
        expect(second.path, equals(first.path));
        expect(second.readAsBytesSync(), equals(content));
        expect(
          releaseArtifactsDirectory().listSync().map((e) => e.path),
          equals([first.path]),
        );
        verify(() => progress.complete('Downloading (cached)')).called(1);
      });

      test(
        'normalizes uppercase hashes for downloads and cached reuse',
        () async {
          final first = await download(
            artifactWithHash(contentHash.toUpperCase()),
          );
          final second = await download(artifactWithHash(contentHash));

          expect(requests, equals(1));
          expect(p.basename(first.path), equals('7-$contentHash'));
          expect(second.path, equals(first.path));
          expect(second.readAsBytesSync(), equals(content));
        },
      );

      for (final entry in {
        'empty': '',
        'short': 'a' * 63,
        'long': 'a' * 65,
        'non-hex': 'g' * 64,
        'slash': '${'a' * 30}/../${'a' * 30}',
        'backslash': '${'a' * 30}\\..\\${'a' * 30}',
        'newline': '${'a' * 63}\n',
        'trailing newline': '$contentHash\n',
        'leading whitespace': ' $contentHash',
        'trailing whitespace': '$contentHash ',
        'control characters': '${'a' * 63}\u001b',
        'non-ASCII': '${'a' * 63}ａ',
      }.entries) {
        test(
          'rejects ${entry.key} hash metadata before cache or network I/O',
          () async {
            await expectLater(
              download(artifactWithHash(entry.value)),
              throwsA(
                isA<FormatException>().having(
                  (e) => e.message,
                  'message',
                  'Release artifact 7 has an invalid SHA-256 hash; '
                      'expected exactly 64 hexadecimal characters.',
                ),
              ),
            );

            verifyNever(() => shorebirdEnv.shorebirdRoot);
            verifyNever(() => storageClient.send(any()));
            verifyNever(() => logger.progress(any()));
            verify(
              () => logger.err(
                'Release artifact 7 has an invalid SHA-256 hash; '
                'expected exactly 64 hexadecimal characters.',
              ),
            ).called(1);
            expect(shorebirdRoot.listSync(), isEmpty);
          },
        );
      }

      test('downloads again when the cached copy is corrupt', () async {
        final artifact = artifactWithHash(contentHash);
        final first = await download(artifact);
        first.writeAsBytesSync([9]);

        final second = await download(artifact);

        expect(requests, equals(2));
        expect(second.readAsBytesSync(), equals(content));
      });

      test(
        'reports an invalid artifact size before cache or network I/O',
        () async {
          await expectLater(
            download(artifactWithHash(contentHash, size: 0)),
            throwsA(isA<FormatException>()),
          );

          verify(
            () => logger.err(
              'The server returned an invalid release artifact size. '
              'Expected between 1 byte and 2 GiB.',
            ),
          ).called(1);
          verifyNever(() => shorebirdEnv.shorebirdRoot);
          verifyNever(() => storageClient.send(any()));
        },
      );

      test(
        'rejects mismatching bytes, deletes them, and retries next time',
        () async {
          final expectedHash = sha256.convert([9]).toString();
          final artifact = artifactWithHash(expectedHash);
          for (var attempt = 0; attempt < 2; attempt++) {
            await expectLater(
              download(artifact),
              throwsA(
                isA<Exception>().having(
                  (e) => e.toString(),
                  'message',
                  'Exception: Release artifact 7 failed SHA-256 verification: '
                      'expected $expectedHash, got $contentHash. '
                      'Run the command again to download it again.',
                ),
              ),
            );
            expect(releaseArtifactsDirectory().listSync(), isEmpty);
          }

          expect(requests, equals(2));
          verify(
            () => logger.err(
              'Release artifact 7 failed SHA-256 verification: '
              'expected $expectedHash, got $contentHash. '
              'Run the command again to download it again.',
            ),
          ).called(2);
        },
      );

      test(
        'recovers after mismatching bytes and caches the valid retry',
        () async {
          final artifact = artifactWithHash(contentHash);
          final cached = await download(artifact);
          cached.writeAsBytesSync([9]);
          when(() => storageClient.send(any())).thenAnswer((_) async {
            requests++;
            return http.StreamedResponse(
              Stream.value([9, 9, 9]),
              HttpStatus.ok,
            );
          });

          await expectLater(download(artifact), throwsA(isA<Exception>()));
          expect(releaseArtifactsDirectory().listSync(), isEmpty);

          when(() => storageClient.send(any())).thenAnswer((_) async {
            requests++;
            return http.StreamedResponse(Stream.value(content), HttpStatus.ok);
          });
          final recovered = await download(artifact);
          final reused = await download(artifact);

          expect(requests, equals(3));
          expect(recovered.readAsBytesSync(), equals(content));
          expect(reused.path, equals(recovered.path));
          expect(releaseArtifactsDirectory().listSync(), hasLength(1));
        },
      );

      test('uses the download when it cannot be moved into place', () async {
        final artifact = artifactWithHash(contentHash);
        // A directory in the way makes the rename fail on every OS, as a
        // copy held open by another run does on Windows.
        Directory(
          p.join(releaseArtifactsDirectory().path, '7-$contentHash', 'x'),
        ).createSync(recursive: true);

        final file = await download(artifact);

        expect(file.readAsBytesSync(), equals(content));
        expect(p.dirname(file.path), isNot(releaseArtifactsDirectory().path));
        expect(file.parent.existsSync(), isTrue);
      });

      test('deletes a failed download', () async {
        when(() => storageClient.send(any())).thenAnswer(
          (_) async => http.StreamedResponse(
            Stream<List<int>>.error(Exception('connection reset')),
            HttpStatus.ok,
          ),
        );

        await expectLater(
          download(artifactWithHash(contentHash)),
          throwsA(isA<Exception>()),
        );
        expect(releaseArtifactsDirectory().listSync(), isEmpty);
      });

      test(
        'deletes a partially written download on failure and can retry',
        () async {
          when(() => storageClient.send(any())).thenAnswer(
            (_) async => http.StreamedResponse(
              Stream<List<int>>.multi((controller) {
                controller
                  ..add(content)
                  ..addError(Exception('connection reset'));
                unawaited(controller.close());
              }),
              HttpStatus.ok,
            ),
          );

          await expectLater(
            download(artifactWithHash(contentHash)),
            throwsA(isA<Exception>()),
          );
          expect(releaseArtifactsDirectory().listSync(), isEmpty);

          when(() => storageClient.send(any())).thenAnswer(
            (_) async =>
                http.StreamedResponse(Stream.value(content), HttpStatus.ok),
          );
          expect(
            (await download(artifactWithHash(contentHash))).readAsBytesSync(),
            equals(content),
          );
        },
      );

      test(
        'deletes the owned directory when reading the download fails',
        () async {
          artifactManager = _DownloadCallbackArtifactManager((
            outputPath,
          ) async {
            final downloaded = File(outputPath)..writeAsBytesSync(content);
            // Make hashing fail after a completed download, rather than during
            // HTTP streaming. The sibling proves cleanup owns the entire
            // temporary directory.
            File(
              p.join(downloaded.parent.path, 'partial'),
            ).writeAsBytesSync([9]);
            downloaded.deleteSync();
            return downloaded;
          });

          await expectLater(
            download(artifactWithHash(contentHash)),
            throwsA(isA<FileSystemException>()),
          );

          expect(releaseArtifactsDirectory().listSync(), isEmpty);
          verifyNever(() => storageClient.send(any()));
        },
      );
    });

    group('extractZip', () {
      test('unzips provided file to provided output path', () async {
        final zipFile = File(p.join(fixturesDirectory, 'aabs', 'base.aab'));
        final tempDir = Directory.systemTemp.createTempSync();

        expect(tempDir.listSync(recursive: true), isEmpty);
        await expectLater(
          runWithOverrides(
            () => artifactManager.extractZip(
              zipFile: zipFile,
              outputDirectory: tempDir,
            ),
          ),
          completes,
        );
        expect(tempDir.listSync(recursive: true), hasLength(146));
      });

      test('throws when an entry is damaged', () async {
        final tempDir = Directory.systemTemp.createTempSync();
        final zipFile = File(p.join(tempDir.path, 'damaged.zip'))
          ..writeAsBytesSync(damagedZipBytes());
        final outputDirectory = Directory(p.join(tempDir.path, 'out'));

        await expectLater(
          runWithOverrides(
            () => artifactManager.extractZip(
              zipFile: zipFile,
              outputDirectory: outputDirectory,
            ),
          ),
          throwsA(isA<ArchiveException>()),
        );
      });

      for (final unsafePath in [
        '../escape.txt',
        'nested/../../escape.txt',
        r'..\escape.txt',
        '/etc/passwd',
        r'C:\Windows\evil.dll',
      ]) {
        test('refuses ZIP-slip path "$unsafePath"', () async {
          final tempDir = createSystemTemp();
          final outputDirectory = Directory(p.join(tempDir.path, 'out'))
            ..createSync();
          final archive = Archive()
            ..addFile(ArchiveFile.string('safe.txt', 'ok'))
            ..addFile(ArchiveFile.string(unsafePath, 'evil'));
          final zipFile = File(p.join(tempDir.path, 'slip.zip'))
            ..writeAsBytesSync(ZipEncoder().encode(archive));

          await expectLater(
            runWithOverrides(
              () => artifactManager.extractZip(
                zipFile: zipFile,
                outputDirectory: outputDirectory,
              ),
            ),
            throwsA(isA<ArchiveException>()),
          );
          expect(
            File(p.join(tempDir.path, 'escape.txt')).existsSync(),
            isFalse,
          );
          expect(outputDirectory.listSync(), isEmpty);
        });
      }

      test('refuses ZIP containing a symbolic link', () async {
        final tempDir = createSystemTemp();
        final outputDirectory = Directory(p.join(tempDir.path, 'out'))
          ..createSync();
        final archive = Archive()
          ..addFile(ArchiveFile.string('safe.txt', 'ok'))
          ..addFile(ArchiveFile.symlink('evil_link', '../../etc/passwd'));
        final zipFile = File(p.join(tempDir.path, 'symlink.zip'))
          ..writeAsBytesSync(ZipEncoder().encode(archive));

        await expectLater(
          runWithOverrides(
            () => artifactManager.extractZip(
              zipFile: zipFile,
              outputDirectory: outputDirectory,
            ),
          ),
          throwsA(isA<ArchiveException>()),
        );
        expect(outputDirectory.listSync(), isEmpty);
      });

      test('refuses ZIP exceeding maxSize before writing', () async {
        final tempDir = createSystemTemp();
        final outputDirectory = Directory(p.join(tempDir.path, 'out'))
          ..createSync();
        final archive = Archive()
          ..addFile(ArchiveFile.string('big.txt', 'a' * 128));
        final zipFile = File(p.join(tempDir.path, 'big.zip'))
          ..writeAsBytesSync(ZipEncoder().encode(archive));

        await expectLater(
          ArtifactManager.extractZipSafe(
            zipFile: zipFile,
            outputDirectory: outputDirectory,
            maxSize: 64,
          ),
          throwsA(isA<ArchiveException>()),
        );
        expect(outputDirectory.listSync(), isEmpty);
      });
    });

    group('extractTarSafe', () {
      test('extracts a valid tar archive', () async {
        final tempDir = createSystemTemp();
        final outputDirectory = Directory(p.join(tempDir.path, 'out'))
          ..createSync();
        final archive = Archive()
          ..addFile(ArchiveFile.string('dir/hello.txt', 'hello'));
        final tarFile = File(p.join(tempDir.path, 'valid.tar'))
          ..writeAsBytesSync(TarEncoder().encode(archive));

        await ArtifactManager.extractTarSafe(
          tarFile: tarFile,
          outputDirectory: outputDirectory,
        );

        expect(
          File(p.join(outputDirectory.path, 'dir', 'hello.txt'))
              .readAsStringSync(),
          equals('hello'),
        );
      });

      for (final unsafePath in [
        '../escape.txt',
        'sub/../../escape.txt',
        '/tmp/evil.txt',
      ]) {
        test('refuses tar-slip path "$unsafePath"', () async {
          final tempDir = createSystemTemp();
          final outputDirectory = Directory(p.join(tempDir.path, 'out'))
            ..createSync();
          final archive = Archive()
            ..addFile(ArchiveFile.string('safe.txt', 'ok'))
            ..addFile(ArchiveFile.string(unsafePath, 'evil'));
          final tarFile = File(p.join(tempDir.path, 'slip.tar'))
            ..writeAsBytesSync(TarEncoder().encode(archive));

          await expectLater(
            ArtifactManager.extractTarSafe(
              tarFile: tarFile,
              outputDirectory: outputDirectory,
            ),
            throwsA(isA<ArchiveException>()),
          );
          expect(
            File(p.join(tempDir.path, 'escape.txt')).existsSync(),
            isFalse,
          );
          expect(outputDirectory.listSync(), isEmpty);
        });
      }

      test('refuses tar containing a symbolic link', () async {
        final tempDir = createSystemTemp();
        final outputDirectory = Directory(p.join(tempDir.path, 'out'))
          ..createSync();
        final archive = Archive()
          ..addFile(ArchiveFile.symlink('link', '../../etc/passwd'));
        final tarFile = File(p.join(tempDir.path, 'symlink.tar'))
          ..writeAsBytesSync(TarEncoder().encode(archive));

        await expectLater(
          ArtifactManager.extractTarSafe(
            tarFile: tarFile,
            outputDirectory: outputDirectory,
          ),
          throwsA(isA<ArchiveException>()),
        );
        expect(outputDirectory.listSync(), isEmpty);
      });
    });

    group('extractReleaseSupplement', () {
      test(
        'preserves all regular supplement artifacts and directories',
        () async {
          final root = createSystemTemp();
          final output = Directory(p.join(root.path, 'output'))..createSync();
          final contents = <String, List<int>>{
            'obfuscation_map.json': [123, 125],
            'baseline.bytecode': [0, 1, 255, 42],
            'baseline.json': [123, 125, 10],
            'App.ct.link': [1, 2, 3],
            'App.class_table.json': [123, 125],
            'App.ft.link': [4, 5, 6],
            'App.field_table.json': [123, 125],
            'App.dt.link': [7, 8, 9],
            'App.dispatch_table.json': [123, 125],
            'App.dd.link': [10, 11],
            'App.dd_callers.link': [12, 13],
            'App.dd_resolution.tsv': [65, 9, 66],
            'future/metadata.bin': [0, 7, 128, 255],
          };
          final archive = Archive()..add(ArchiveFile.directory('empty/'));
          for (final entry in contents.entries) {
            archive.add(
              ArchiveFile(entry.key, entry.value.length, entry.value),
            );
          }
          final zip = File(p.join(root.path, 'supplement.zip'))
            ..writeAsBytesSync(ZipEncoder().encode(archive));

          await artifactManager.extractReleaseSupplement(
            zipFile: zip,
            outputDirectory: output,
          );

          for (final entry in contents.entries) {
            expect(
              File(p.join(output.path, entry.key)).readAsBytesSync(),
              entry.value,
            );
          }
          expect(Directory(p.join(output.path, 'empty')).existsSync(), isTrue);
          expect(
            output.listSync(recursive: true).whereType<File>(),
            hasLength(contents.length),
          );
        },
      );
    });

    group('androidArchsDirectory', () {
      late Directory projectRoot;
      late Directory strippedNativeLibsDirectory;

      setUp(() {
        projectRoot = Directory.systemTemp.createTempSync();
        strippedNativeLibsDirectory = Directory(
          p.join(
            projectRoot.path,
            'build',
            'app',
            'intermediates',
            'stripped_native_libs',
          ),
        )..createSync(recursive: true);
      });

      group('without flavor', () {
        setUp(() {});

        test('returns null if no directories exist at the expected paths', () {
          final result = ArtifactManager.androidArchsDirectory(
            projectRoot: projectRoot,
          );

          expect(result, isNull);
        });

        test(
          'returns a path containing stripReleaseDebugSymbols if it exists',
          () {
            final stripNativeDebugLibsDirectory = Directory(
              p.join(
                strippedNativeLibsDirectory.path,
                'release',
                'stripReleaseDebugSymbols',
                'out',
                'lib',
              ),
            )..createSync(recursive: true);

            // Create paths with and without the stripReleaseDebugSymbols
            // directory to ensure the method returns the correct path when both
            // exist.
            Directory(
              p.join(strippedNativeLibsDirectory.path, 'release', 'out', 'lib'),
            ).createSync(recursive: true);

            final result = ArtifactManager.androidArchsDirectory(
              projectRoot: projectRoot,
            );

            expect(result, isNotNull);
            expect(result!.path, equals(stripNativeDebugLibsDirectory.path));
          },
        );

        test(
          '''returns a path not containing stripReleaseDebugSymbols no path containing stripReleaseDebugSymbols exists''',
          () {
            final noStripReleaseDebugSymbolsPath = Directory(
              p.join(strippedNativeLibsDirectory.path, 'release', 'out', 'lib'),
            )..createSync(recursive: true);

            final result = ArtifactManager.androidArchsDirectory(
              projectRoot: projectRoot,
            );

            expect(result, isNotNull);
            expect(result!.path, equals(noStripReleaseDebugSymbolsPath.path));
          },
        );
      });

      group('with a flavor named "internal"', () {
        const flavor = 'internal';

        test('returns null if no directories exist at the expected paths', () {
          final result = ArtifactManager.androidArchsDirectory(
            projectRoot: projectRoot,
            flavor: flavor,
          );

          expect(result, isNull);
        });

        test(
          '''returns a path containing stripInternalReleaseDebugSymbols if it exists''',
          () {
            final stripNativeDebugLibsDirectory = Directory(
              p.join(
                strippedNativeLibsDirectory.path,
                'internalRelease',
                'stripInternalReleaseDebugSymbols',
                'out',
                'lib',
              ),
            )..createSync(recursive: true);

            // Create paths with and without the stripReleaseDebugSymbols
            // directory to ensure the method returns the correct path when both
            // exist.
            Directory(
              p.join(
                strippedNativeLibsDirectory.path,
                'internalRelease',
                'out',
                'lib',
              ),
            ).createSync(recursive: true);

            final result = ArtifactManager.androidArchsDirectory(
              projectRoot: projectRoot,
              flavor: flavor,
            );

            expect(result, isNotNull);
            expect(result!.path, equals(stripNativeDebugLibsDirectory.path));
          },
        );

        test(
          '''returns a path not containing stripInternalReleaseDebugSymbols no path containing stripInternalReleaseDebugSymbols exists''',
          () {
            final noStripReleaseDebugSymbolsPath = Directory(
              p.join(
                strippedNativeLibsDirectory.path,
                'internalRelease',
                'out',
                'lib',
              ),
            )..createSync(recursive: true);

            final result = ArtifactManager.androidArchsDirectory(
              projectRoot: projectRoot,
              flavor: flavor,
            );

            expect(result, isNotNull);
            expect(result!.path, equals(noStripReleaseDebugSymbolsPath.path));
          },
        );
      });
    });

    group('extractAndroidLibappsFromAab', () {
      test('extracts a non-empty libapp.so for every arch in the '
          'aab', () async {
        final aab = File(
          p.join(fixturesDirectory, 'aabs', 'changed_asset.aab'),
        );

        final dir = Directory.systemTemp.createTempSync();
        addTearDown(() => dir.deleteSync(recursive: true));

        await ArtifactManager.extractAndroidLibappsFromAab(aab, into: dir);

        final archDirs =
            dir
                .listSync()
                .whereType<Directory>()
                .map((d) => p.basename(d.path))
                .toList()
              ..sort();
        expect(archDirs, equals(['arm64-v8a', 'armeabi-v7a', 'x86_64']));
        for (final arch in archDirs) {
          final libapp = File(p.join(dir.path, arch, 'libapp.so'));
          expect(libapp.existsSync(), isTrue, reason: arch);
          expect(libapp.lengthSync(), greaterThan(0), reason: arch);
        }
      });

      test('refuses path traversal in AAB arch segment', () async {
        final tempDir = createSystemTemp();
        final into = Directory(p.join(tempDir.path, 'out'))..createSync();
        final maliciousAab = File(p.join(tempDir.path, 'evil.aab'))
          ..writeAsBytesSync(
            ZipEncoder().encode(
              Archive()..addFile(
                ArchiveFile.string('base/lib/../libapp.so', 'evil'),
              ),
            ),
          );

        await expectLater(
          ArtifactManager.extractAndroidLibappsFromAab(
            maliciousAab,
            into: into,
          ),
          throwsA(isA<ArchiveException>()),
        );
        expect(File(p.join(tempDir.path, 'libapp.so')).existsSync(), isFalse);
      });
    });

    group('withAndroidArchsDirectoryFromAab', () {
      late Directory projectRoot;
      final aab = File(p.join(fixturesDirectory, 'aabs', 'changed_asset.aab'));

      Directory strippedOutLib() => Directory(
        p.join(
          projectRoot.path,
          'build',
          'app',
          'intermediates',
          'stripped_native_libs',
          'release',
          'stripReleaseDebugSymbols',
          'out',
          'lib',
        ),
      );

      setUp(() {
        projectRoot = Directory.systemTemp.createTempSync();
      });

      test('extracts from the aab even when the stripped dir contains '
          'libapp.so', () async {
        // The strip output can be stale (left over from a previous build when
        // AGP's strip task emits nothing), so the aab always wins.
        final stripped = strippedOutLib()..createSync(recursive: true);
        const staleContents = 'stale-stripped-libapp';
        File(p.join(stripped.path, 'arm64-v8a', 'libapp.so'))
          ..createSync(recursive: true)
          ..writeAsStringSync(staleContents);

        await ArtifactManager.withAndroidArchsDirectoryFromAab(
          projectRoot: projectRoot,
          aab: aab,
          action: (result) async {
            expect(result, isNotNull);
            expect(result!.path, isNot(equals(stripped.path)));
            final libapp = File(p.join(result.path, 'arm64-v8a', 'libapp.so'));
            expect(libapp.existsSync(), isTrue);
            expect(libapp.lengthSync(), isNot(equals(staleContents.length)));
          },
        );
      });

      test('extracts from the aab when no stripped dir exists', () async {
        await ArtifactManager.withAndroidArchsDirectoryFromAab(
          projectRoot: projectRoot,
          aab: aab,
          action: (result) async {
            expect(result, isNotNull);
            expect(
              File(p.join(result!.path, 'x86_64', 'libapp.so')).existsSync(),
              isTrue,
            );
          },
        );
      });

      test('deletes the extracted libraries once action completes', () async {
        final result = await ArtifactManager.withAndroidArchsDirectoryFromAab(
          projectRoot: projectRoot,
          aab: aab,
          action: (result) async => result,
        );

        expect(result, isNotNull);
        expect(result!.existsSync(), isFalse);
      });

      test('deletes the extracted libraries when action throws', () async {
        Directory? extracted;
        var calls = 0;
        await expectLater(
          ArtifactManager.withAndroidArchsDirectoryFromAab(
            projectRoot: projectRoot,
            aab: aab,
            action: (result) async {
              calls++;
              extracted = result;
              throw Exception('oops');
            },
          ),
          throwsException,
        );

        // The action's own error must not be taken for an extraction failure
        // and retried against the stripped dir.
        expect(calls, equals(1));
        expect(extracted, isNotNull);
        expect(extracted!.existsSync(), isFalse);
      });

      test(
        'protocol 2 forbids intermediate fallback for missing or invalid AAB',
        () async {
          final stripped = strippedOutLib()..createSync(recursive: true);
          File(p.join(stripped.path, 'arm64-v8a', 'libapp.so'))
            ..createSync(recursive: true)
            ..writeAsStringSync('stale');
          var calls = 0;
          for (final aab in <File?>[
            null,
            File('missing.aab'),
            File('invalid.aab')..writeAsStringSync('invalid ZIP'),
          ]) {
            await expectLater(
              () => ArtifactManager.withAndroidArchsDirectoryFromAab(
                projectRoot: projectRoot,
                aab: aab,
                requireAab: true,
                action: (_) async => calls++,
              ),
              throwsA(isA<Exception>()),
            );
          }
          expect(calls, 0);
        },
      );

      test('falls back to the stripped dir when no aab is provided', () async {
        final stripped = strippedOutLib()..createSync(recursive: true);

        final result = await ArtifactManager.withAndroidArchsDirectoryFromAab(
          projectRoot: projectRoot,
          action: (result) async => result,
        );

        expect(result, isNotNull);
        expect(result!.path, equals(stripped.path));
      });

      test('falls back to the stripped dir when the aab is not a valid '
          'zip', () async {
        // Extraction verifies the archive, so input without a zip central
        // directory throws and takes the extraction-failure fallback.
        final stripped = strippedOutLib()..createSync(recursive: true);
        final invalidAab = File(p.join(projectRoot.path, 'invalid.aab'))
          ..createSync(recursive: true)
          ..writeAsStringSync('not a zip');

        final result = await runWithOverrides(
          () => ArtifactManager.withAndroidArchsDirectoryFromAab(
            projectRoot: projectRoot,
            aab: invalidAab,
            action: (result) async => result,
          ),
        );

        expect(result, isNotNull);
        expect(result!.path, equals(stripped.path));
        verify(
          () => logger.detail(
            any(that: contains('Failed to extract libapp.so')),
          ),
        ).called(1);
      });

      test('falls back to the stripped dir when the aab is '
          'corrupt', () async {
        final stripped = strippedOutLib()..createSync(recursive: true);
        // A structurally valid zip whose libapp.so entry has a payload that
        // cannot be decompressed: extraction throws when the entry is read.
        final bytes = damagedZipBytes(
          entryName: 'base/lib/arm64-v8a/libapp.so',
        );
        final corruptAab = File(p.join(projectRoot.path, 'corrupt.aab'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);

        final result = await runWithOverrides(
          () => ArtifactManager.withAndroidArchsDirectoryFromAab(
            projectRoot: projectRoot,
            aab: corruptAab,
            action: (result) async => result,
          ),
        );

        expect(result, isNotNull);
        expect(result!.path, equals(stripped.path));
        verify(
          () => logger.detail(
            any(that: contains('Failed to extract libapp.so')),
          ),
        ).called(1);
      });

      test('falls back to the stripped dir when the aab contains no '
          'libapp.so', () async {
        final stripped = strippedOutLib()..createSync(recursive: true);
        final libappLessAab = File(p.join(projectRoot.path, 'no_libapp.aab'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(
            ZipEncoder().encode(
              Archive()..addFile(
                ArchiveFile.string('base/lib/arm64-v8a/libflutter.so', 'so'),
              ),
            ),
          );

        final result = await runWithOverrides(
          () => ArtifactManager.withAndroidArchsDirectoryFromAab(
            projectRoot: projectRoot,
            aab: libappLessAab,
            action: (result) async => result,
          ),
        );

        expect(result, isNotNull);
        expect(result!.path, equals(stripped.path));
        expect(stripped.existsSync(), isTrue);
        verify(
          () => logger.detail(
            any(that: contains('No libapp.so entries found')),
          ),
        ).called(1);
      });

      test('returns null when there is no stripped dir and no aab', () async {
        final result = await ArtifactManager.withAndroidArchsDirectoryFromAab(
          projectRoot: projectRoot,
          action: (result) async => result,
        );

        expect(result, isNull);
      });
    });

    group('describeMissingLibappInAab', () {
      late Directory tempDir;

      File aabWith(List<String> entryNames) {
        final archive = Archive();
        for (final name in entryNames) {
          archive.addFile(ArchiveFile.string(name, 'data'));
        }
        return File(p.join(tempDir.path, 'app.aab'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(ZipEncoder().encode(archive));
      }

      setUp(() {
        tempDir = Directory.systemTemp.createTempSync();
      });

      test('returns null when the aab does not exist', () async {
        final result = await ArtifactManager.describeMissingLibappInAab(
          File(p.join(tempDir.path, 'missing.aab')),
        );

        expect(result, isNull);
      });

      test('returns null when the aab contains libapp.so', () async {
        final aab = File(
          p.join(fixturesDirectory, 'aabs', 'changed_asset.aab'),
        );

        final result = await ArtifactManager.describeMissingLibappInAab(aab);

        expect(result, isNull);
      });

      test('returns null when the aab is not a valid zip', () async {
        // Input with no zip structure must not be reported as a dropped
        // libapp.so.
        final invalidAab = File(p.join(tempDir.path, 'invalid.aab'))
          ..createSync(recursive: true)
          ..writeAsStringSync('not a zip');

        final result = await ArtifactManager.describeMissingLibappInAab(
          invalidAab,
        );

        expect(result, isNull);
      });

      test('returns null when the aab has no entries', () async {
        final result = await ArtifactManager.describeMissingLibappInAab(
          aabWith([]),
        );

        expect(result, isNull);
      });

      test('reports the other native libs when libapp.so is missing', () async {
        final aab = aabWith([
          'base/manifest/AndroidManifest.xml',
          'base/lib/arm64-v8a/libflutter.so',
          'base/lib/armeabi-v7a/libflutter.so',
        ]);

        final result = await ArtifactManager.describeMissingLibappInAab(aab);

        expect(result, isNotNull);
        expect(
          result,
          contains('does not contain libapp.so for any architecture'),
        );
        expect(result, contains('arm64-v8a -> libflutter.so'));
        expect(result, contains('armeabi-v7a -> libflutter.so'));
      });

      test('reports no native libs when base/lib is empty', () async {
        final aab = aabWith(['base/manifest/AndroidManifest.xml']);

        final result = await ArtifactManager.describeMissingLibappInAab(aab);

        expect(result, isNotNull);
        expect(result, contains('found no native libraries under base/lib'));
      });
    });

    group('getXcarchiveDirectory', () {
      group('when archive directory exists', () {
        late Directory archiveDirectory;

        setUp(() {
          archiveDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'ios',
              'archive',
              'Runner.xcarchive',
            ),
          )..createSync(recursive: true);
        });

        test('returns path to archive directory', () async {
          final result = runWithOverrides(
            () => artifactManager.getXcarchiveDirectory(),
          );

          expect(result, isNotNull);
          expect(result!.path, equals(archiveDirectory.path));
        });
      });

      group('when multiple xcarchive directories exist', () {
        late Directory oldArchiveDirectory;
        late Directory newArchiveDirectory;

        setUp(() {
          oldArchiveDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'ios',
              'archive',
              'Runner.xcarchive',
            ),
          )..createSync(recursive: true);
          newArchiveDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'ios',
              'archive',
              'Runner2.xcarchive',
            ),
          )..createSync(recursive: true);
          // Set explicit modification times so newArchiveDirectory is newer.
          _setDirectoryMtime(oldArchiveDirectory, DateTime(2024));
          _setDirectoryMtime(newArchiveDirectory, DateTime(2025));
        });

        test('selects the most recently updated xcarchive', () async {
          final firstResult = runWithOverrides(
            () => artifactManager.getXcarchiveDirectory(),
          );
          // The new archive directory should be selected because it was
          // created after the old archive directory.
          expect(firstResult!.path, equals(newArchiveDirectory.path));

          // Now recreate the old archive directory and ensure it is selected.
          oldArchiveDirectory.deleteSync(recursive: true);
          oldArchiveDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'ios',
              'archive',
              'Runner.xcarchive',
            ),
          )..createSync(recursive: true);
          final secondResult = runWithOverrides(
            () => artifactManager.getXcarchiveDirectory(),
          );
          expect(secondResult!.path, equals(oldArchiveDirectory.path));
        });
      }, testOn: 'mac-os');

      group('when archive directory does not exist', () {
        test('returns null', () {
          expect(
            runWithOverrides(artifactManager.getXcarchiveDirectory),
            isNull,
          );
        });
      });
    });

    group('getMacOSAppDirectory', () {
      group('when .app directory exists', () {
        late Directory archiveDirectory;

        setUp(() {
          archiveDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'macos',
              'Build',
              'Products',
              'Release',
              'Runner.app',
            ),
          )..createSync(recursive: true);
        });

        test('returns path to app directory', () async {
          final result = runWithOverrides(
            () => artifactManager.getMacOSAppDirectory(),
          );

          expect(result!.path, equals(archiveDirectory.path));
        });
      });

      group('when multiple .app directories exist', () {
        late Directory oldAppDirectory;
        late Directory newAppDirectory;

        setUp(() {
          oldAppDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'macos',
              'Build',
              'Products',
              'Release',
              'Runner.app',
            ),
          )..createSync(recursive: true);
          newAppDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'macos',
              'Build',
              'Products',
              'Release',
              'Runner2.app',
            ),
          )..createSync(recursive: true);
          // Set explicit modification times so newAppDirectory is newer.
          _setDirectoryMtime(oldAppDirectory, DateTime(2024));
          _setDirectoryMtime(newAppDirectory, DateTime(2025));
        });

        test('selects the most recently updated app', () async {
          final firstResult = runWithOverrides(
            artifactManager.getMacOSAppDirectory,
          );
          // The new app directory should be selected because it was
          // created after the old app directory.
          expect(firstResult!.path, equals(newAppDirectory.path));

          // Now recreate the old app directory and ensure it is selected.
          oldAppDirectory.deleteSync(recursive: true);
          oldAppDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'macos',
              'Build',
              'Products',
              'Release',
              'Runner.app',
            ),
          )..createSync(recursive: true);
          final secondResult = runWithOverrides(
            artifactManager.getMacOSAppDirectory,
          );
          expect(secondResult!.path, equals(oldAppDirectory.path));
        });
      }, testOn: 'mac-os');

      group('when app directory does not exist', () {
        test('returns null', () {
          expect(
            runWithOverrides(artifactManager.getMacOSAppDirectory),
            isNull,
          );
        });
      });

      group('when a flavor is provided', () {
        const flavor = 'my-flavor';
        late Directory appDirectory;

        setUp(() {
          appDirectory = Directory(
            p.join(
              projectRoot.path,
              'build',
              'macos',
              'Build',
              'Products',
              'Release-$flavor',
              'my.app',
            ),
          )..createSync(recursive: true);
        });

        test('includes flavor in lookup path', () async {
          final result = runWithOverrides(
            () => artifactManager.getMacOSAppDirectory(flavor: flavor),
          );

          expect(result!.path, equals(appDirectory.path));
        });
      });
    });

    group('getIosAppDirectory', () {
      group('when applications directory does not exist', () {
        test('returns null', () {
          final xcarchiveDirectory = Directory.systemTemp.createTempSync();
          expect(
            runWithOverrides(
              () => artifactManager.getIosAppDirectory(
                xcarchiveDirectory: xcarchiveDirectory,
              ),
            ),
            isNull,
          );
        });
      });

      group('when applications directory exists', () {
        late Directory applicationsDirectory;
        late Directory xcarchiveDirectory;

        setUp(() {
          xcarchiveDirectory = Directory.systemTemp.createTempSync();
          applicationsDirectory = Directory(
            p.join(
              xcarchiveDirectory.path,
              'Products',
              'Applications',
              'Runner.app',
            ),
          )..createSync(recursive: true);
        });

        test('returns path to applications directory', () {
          final result = runWithOverrides(
            () => artifactManager.getIosAppDirectory(
              xcarchiveDirectory: xcarchiveDirectory,
            ),
          );

          expect(result, isNotNull);
          expect(result!.path, equals(applicationsDirectory.path));
        });
      });
    });

    group('getLinuxReleaseDirectory', () {
      test('returns correct path', () {
        expect(
          runWithOverrides(() => artifactManager.linuxBundleDirectory).path,
          equals(
            p.join(
              projectRoot.path,
              'build',
              'linux',
              'x64',
              'release',
              'bundle',
            ),
          ),
        );
      });
    });

    group('getWindowsReleaseDirectory', () {
      test('returns correct path', () {
        expect(
          runWithOverrides(artifactManager.getWindowsReleaseDirectory).path,
          equals(
            p.join(
              projectRoot.path,
              'build',
              'windows',
              'x64',
              'runner',
              'Release',
            ),
          ),
        );
      });

      test('returns the arm64 build on an arm64 machine', () {
        when(() => abi.current).thenReturn(Abi.windowsArm64);
        expect(
          runWithOverrides(artifactManager.getWindowsReleaseDirectory).path,
          equals(
            p.join(
              projectRoot.path,
              'build',
              'windows',
              'arm64',
              'runner',
              'Release',
            ),
          ),
        );
      });
    });

    group('getIpa', () {
      group('when ipa build directory does not exist', () {
        test('returns null', () {
          expect(runWithOverrides(artifactManager.getIpa), isNull);
        });
      });

      group('when ipa build directory exists', () {
        late Directory ipaBuildDirectory;
        late File ipaFile;

        setUp(() {
          ipaBuildDirectory = Directory(
            p.join(projectRoot.path, 'build', 'ios', 'ipa'),
          )..createSync(recursive: true);
          ipaFile = File(p.join(ipaBuildDirectory.path, 'Runner.ipa'))
            ..createSync();
        });

        test('returns path to ipa file', () {
          final result = runWithOverrides(artifactManager.getIpa);

          expect(result, isNotNull);
          expect(result!.path, equals(ipaFile.path));
        });

        test('returns null when multiple ipa files exist', () {
          File(p.join(ipaBuildDirectory.path, 'Runner2.ipa')).createSync();

          expect(runWithOverrides(artifactManager.getIpa), isNull);
          verify(
            () => logger.detail(
              'More than one .ipa file found in ${ipaBuildDirectory.path}',
            ),
          );
        });

        test('returns null when no ipa files exist', () {
          ipaFile.deleteSync();

          expect(runWithOverrides(artifactManager.getIpa), isNull);

          verify(
            () => logger.detail(
              'No .ipa files found in ${ipaBuildDirectory.path}',
            ),
          );
        });
      });
    });

    group('getAppXcframeworkDirectory', () {
      test('returns directory containing App.xcframework', () {
        expect(
          runWithOverrides(artifactManager.getAppXcframeworkDirectory).path,
          equals(
            p.join(projectRoot.path, 'build', 'ios', 'framework', 'Release'),
          ),
        );
      });
    });

    group('readAppXcframeworkShorebirdYaml', () {
      test('returns null when the device slice has no shorebird.yaml', () {
        expect(
          runWithOverrides(artifactManager.readAppXcframeworkShorebirdYaml),
          isNull,
        );
      });

      test("returns the device slice's shorebird.yaml", () {
        File(
            p.join(
              projectRoot.path,
              'build',
              'ios',
              'framework',
              'Release',
              'App.xcframework',
              'ios-arm64',
              'App.framework',
              'flutter_assets',
              'shorebird.yaml',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync('app_id: internal-app-id');

        expect(
          runWithOverrides(artifactManager.readAppXcframeworkShorebirdYaml),
          'app_id: internal-app-id',
        );
      });
    });

    group('getReleaseSupplementDirectory', () {
      Directory? getDirectory({bool create = false}) => runWithOverrides(
        () => artifactManager.getReleaseSupplementDirectory(
          platformSubdir: 'ios',
          create: create,
        ),
      );

      String expectedPath() =>
          p.join(projectRoot.path, 'build', 'ios', 'shorebird');

      group('when the directory does not exist', () {
        test('returns null', () {
          expect(getDirectory(), isNull);
        });

        test('creates the directory when create is true', () {
          expect(getDirectory(create: true)?.path, equals(expectedPath()));
          expect(Directory(expectedPath()).existsSync(), isTrue);
        });
      });

      group('when the directory exists', () {
        setUp(() {
          Directory(expectedPath()).createSync(recursive: true);
        });

        test('returns path to the directory', () {
          expect(getDirectory()?.path, equals(expectedPath()));
        });
      });
    });
  });
}

/// Sets the modification time of [directory] to [mtime].
///
/// Dart's [Directory] does not expose `setLastModifiedSync`, so we shell out
/// to platform-specific commands.
void _setDirectoryMtime(Directory directory, DateTime mtime) {
  final ProcessResult result;
  if (Platform.isWindows) {
    final formatted = mtime.toIso8601String();
    result = Process.runSync('powershell', [
      '-Command',
      "(Get-Item '${directory.path}').LastWriteTime = '$formatted'",
    ]);
  } else {
    result = Process.runSync('touch', [
      '-t',
      _toTouchTimestamp(mtime),
      directory.path,
    ]);
  }
  if (result.exitCode != 0) {
    throw ProcessException(
      'Failed to set mtime',
      [],
      '${result.stderr}',
      result.exitCode,
    );
  }
}

String _toTouchTimestamp(DateTime dt) {
  final y = dt.year.toString().padLeft(4, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final d = dt.day.toString().padLeft(2, '0');
  final h = dt.hour.toString().padLeft(2, '0');
  final min = dt.minute.toString().padLeft(2, '0');
  return '$y$m$d$h$min';
}

/// An [ArtifactManager] whose download is driven by the test instead of by the
/// network and the file system. The real [ArtifactManager.startFileDownload]
/// attaches its progress subscription a microtask after it starts draining the
/// response, so early chunks are raced against that attachment and silently
/// dropped.
class _TestArtifactManager extends ArtifactManager {
  _TestArtifactManager(this.download);

  final FileDownload download;

  @override
  Future<FileDownload> startFileDownload(Uri uri, {String? outputPath}) async =>
      download;
}

/// Overrides only transport so release artifact verification remains real.
class _DownloadCallbackArtifactManager extends ArtifactManager {
  _DownloadCallbackArtifactManager(this.download);

  final Future<File> Function(String outputPath) download;

  @override
  Future<File> downloadPresignedArtifact(
    String url, {
    required int expectedSize,
    String? message,
    String? outputPath,
  }) => download(outputPath!);
}
