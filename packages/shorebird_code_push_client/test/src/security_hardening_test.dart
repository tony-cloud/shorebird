import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

void main() {
  group('CodePushClient security hardening', () {
    test(
      'rejects hostedUri with userinfo even when request omits it',
      () async {
      var sent = false;
      final client = CodePushClient(
        hostedUri: Uri.parse('https://user:secret-pass@api.example.com'),
        httpClient: MockClient((_) async {
          sent = true;
          return http.Response('{}', HttpStatus.ok);
        }),
        customHeaders: const {'Authorization': 'Bearer api-secret'},
      );

      await expectLater(
        client.send(
          http.Request('GET', Uri.parse('https://api.example.com/api/v1/apps')),
        ),
        throwsA(isA<CodePushException>()),
      );
      expect(sent, isFalse);
    });

    test(
      'replaces caller-supplied auth header case-insensitively and scopes '
      'tokens to configured origin',
      () async {
        http.BaseRequest? captured;
        final client = CodePushClient(
          hostedUri: Uri.parse('https://api.example.com'),
          httpClient: MockClient((request) async {
            captured = request;
            return http.Response(
              '{}',
              HttpStatus.ok,
              headers: const {'Shorebird-Notice': '"Maintenance soon."'},
            );
          }),
          customHeaders: const {'Authorization': 'Bearer real-token'},
        );

        final request = http.Request(
          'GET',
          Uri.parse('https://api.example.com/api/v1/apps'),
        )..headers['authorization'] = 'Bearer stale-token';

        final response = await client.send(request);
        expect(response.statusCode, HttpStatus.ok);
        expect(captured, isNotNull);
        final authHeaders = captured!.headers.entries
            .where((e) => e.key.toLowerCase() == 'authorization')
            .toList();
        expect(authHeaders, hasLength(1));
        expect(authHeaders.single.value, 'Bearer real-token');

        // Foreign origin must be refused before attaching auth headers.
        final foreign = http.Request(
          'GET',
          Uri.parse('https://storage.example.com/bucket/object'),
        );
        await expectLater(
          client.send(foreign),
          throwsA(isA<CodePushException>()),
        );
        expect(foreign.headers, isEmpty);
      },
    );

    test(
      'delivers mixed-case Shorebird-Notice header from API origin',
      () async {
      final notices = <String>[];
      final client = CodePushClient(
        hostedUri: Uri.parse('https://api.example.com'),
        onNotice: notices.add,
        httpClient: MockClient(
          (_) async => http.Response(
            '{}',
            HttpStatus.ok,
            headers: const {'Shorebird-Notice': '"Upgrade soon."'},
          ),
        ),
      );

      await client.send(
        http.Request('GET', Uri.parse('https://api.example.com/api/v1/apps')),
      );
      expect(notices, ['Upgrade soon.']);
    });

    test(
      'refuses all API redirects including https->http downgrade and '
      'mixed-case Location on 304 without leaking target',
      () async {
        const secretLocation =
            'http://downgrade.example/steal?token=redirect-secret';
        for (final (status, headers) in [
          (HttpStatus.movedPermanently, const {'Location': secretLocation}),
          (HttpStatus.found, const {'location': secretLocation}),
          (HttpStatus.temporaryRedirect, const {'LOCATION': secretLocation}),
          (HttpStatus.permanentRedirect, const {'Location': secretLocation}),
          (HttpStatus.notModified, const {'Location': secretLocation}),
        ]) {
          final client = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            customHeaders: const {'Authorization': 'Bearer api-secret'},
            httpClient: MockClient((request) async {
              expect(request.followRedirects, isFalse);
              return http.Response(secretLocation, status, headers: headers);
            }),
          );

          await expectLater(
            client.send(
              http.Request(
                'GET',
                Uri.parse('https://api.example.com/api/v1/apps'),
              ),
            ),
            throwsA(
              isA<CodePushException>()
                  .having((e) => e.statusCode, 'statusCode', status)
                  .having(
                    (e) => e.toString(),
                    'message',
                    allOf(
                      contains('refused a redirect'),
                      isNot(contains('redirect-secret')),
                      isNot(contains('api-secret')),
                    ),
                  ),
            ),
          );
        }
      },
    );

    group('resumable upload hardening', () {
      late Directory tempDir;
      late File fixture;

      setUp(() {
        tempDir = Directory.systemTemp.createTempSync('client-sec-');
        fixture = File(p.join(tempDir.path, 'artifact.bin'))
          ..writeAsBytesSync([1, 2, 3, 4, 5]);
      });

      tearDown(() => tempDir.deleteSync(recursive: true));

      CodePushClient makeClient(
        Future<http.StreamedResponse> Function(http.BaseRequest) onStorage,
      ) => CodePushClient(
        hostedUri: Uri.parse('https://api.example.com'),
        uploadRetryBaseDelay: Duration.zero,
        customHeaders: const {'Authorization': 'Bearer api-secret'},
        httpClient: MockClient((request) async {
          expect(request.headers['Authorization'], 'Bearer api-secret');
          return http.Response(
            jsonEncode({
              'id': 1,
              'release_id': 2,
              'arch': 'arm64',
              'platform': 'ios',
              'hash': 'abc',
              'size': 5,
              'url': 'https://storage.example.com/session?token=upload-secret',
              'upload_method': 'resumable',
            }),
            HttpStatus.ok,
          );
        }),
        uploadHttpClient: MockClient.streaming((request, _) async {
          expect(request.followRedirects, isFalse);
          expect(
            request.headers.keys.map((k) => k.toLowerCase()),
            isNot(contains('authorization')),
          );
          return onStorage(request);
        }),
      );

      Future<void> runUpload(CodePushClient client) =>
          client.createReleaseArtifact(
            artifactPath: fixture.path,
            appId: 'app-id',
            releaseId: 2,
            arch: 'arm64',
            platform: ReleasePlatform.ios,
            hash: 'abc',
            canSideload: false,
            podfileLockHash: null,
          );

      test('refuses 308 redirect with mixed-case Location header', () async {
        final client = makeClient(
          (_) async => http.StreamedResponse(
            const Stream.empty(),
            308,
            headers: const {
              'Location': 'http://evil.example/upload?token=upload-secret',
            },
          ),
        );

        await expectLater(
          runUpload(client),
          throwsA(
            isA<CodePushUploadException>().having(
              (e) => e.toString(),
              'message',
              allOf(
                contains('refused a redirect'),
                isNot(contains('upload-secret')),
              ),
            ),
          ),
        );
      });

      test(
        'rejects malformed, overflowing, or fake-completion Range headers on '
        '308',
        () async {
          for (final badRange in [
            'bytes=0-4', // claims all 5 bytes complete on a 308!
            'bytes=0-999', // exceeds total file size
            'bytes=0-9223372036854775807', // int64 overflow on last + 1
            'bytes=0--2', // negative end
            'bytes=1-3', // does not start at 0
            'bytes=0-abc', // non-numeric
            'items=0-2', // wrong unit
          ]) {
            final client = makeClient(
              (_) async => http.StreamedResponse(
                const Stream.empty(),
                308,
                headers: {'Range': badRange},
              ),
            );
            await expectLater(
              runUpload(client),
              throwsA(isA<CodePushUploadException>()),
              reason: 'Range "$badRange" should be rejected',
            );
          }
        },
      );

      test('resumes correctly on valid mixed-case Range header', () async {
        var calls = 0;
        final ranges = <String?>[];
        final client = makeClient((request) async {
          calls++;
          ranges.add(request.headers['content-range']);
          if (calls == 1) {
            return http.StreamedResponse(
              const Stream.empty(),
              308,
              headers: const {'Range': 'bytes=0-2'},
            );
          }
          return http.StreamedResponse(const Stream.empty(), HttpStatus.ok);
        });

        await runUpload(client);
        expect(ranges, ['bytes 0-4/5', 'bytes 3-4/5']);
      });

      test('rejects invalid Range returned by resume offset query', () async {
        var calls = 0;
        final client = makeClient((_) async {
          calls++;
          if (calls == 1) {
            return http.StreamedResponse(
              const Stream.empty(),
              HttpStatus.serviceUnavailable,
            );
          }
          return http.StreamedResponse(
            const Stream.empty(),
            308,
            headers: const {'Range': 'bytes=0-4'},
          );
        });

        await expectLater(
          runUpload(client),
          throwsA(isA<CodePushUploadException>()),
        );
      });
    });

    group('secret redaction in exceptions & private URL responses', () {
      test(
        'redacts tokens, auth headers, cookies, userinfo, and URL query '
        'secrets in unparseable error bodies and handles non-Map JSON',
        () async {
          for (final body in [
            'Upstream failed: Authorization: Bearer super-secret-jwt-123',
            'Proxy error: Basic dXNlcjpwYXNz and X-API-Key: api-key-secret',
            'Leak: Cookie: session=cookie-secret; Set-Cookie: id=set-secret',
            'Grant: https://user:url-pass@storage.example/obj?X-Goog-Signature=sig-secret',
            '["Bearer array-secret-token"]',
            '"https://storage.example/x?token=string-secret"',
          ]) {
            final client = CodePushClient(
              hostedUri: Uri.parse('https://api.example.com'),
              httpClient: MockClient(
                (_) async => http.Response(body, HttpStatus.badGateway),
              ),
            );

            await expectLater(
              client.getApps(),
              throwsA(
                isA<CodePushException>().having(
                  (e) => e.toString(),
                  'toString',
                  allOf([
                    isNot(contains('super-secret-jwt-123')),
                    isNot(contains('dXNlcjpwYXNz')),
                    isNot(contains('api-key-secret')),
                    isNot(contains('cookie-secret')),
                    isNot(contains('set-secret')),
                    isNot(contains('url-pass')),
                    isNot(contains('sig-secret')),
                    isNot(contains('array-secret-token')),
                    isNot(contains('string-secret')),
                  ]),
                ),
              ),
              reason: body,
            );
          }
        },
      );

      test(
        'keeps private upload grants redacted in malformed responses and '
        'error bodies for symbols, build runs, and speed test URLs',
        () async {
          const secretUrl =
              'https://storage.example.com/grant?X-Goog-Signature=grant-secret';
          final tempDir = Directory.systemTemp.createTempSync('private-err-');
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final file = File(p.join(tempDir.path, 'sym.bin'))
            ..writeAsBytesSync([1, 2, 3]);

          // Malformed JSON / wrong field types in createReleaseArtifact must
          // never leak the grant via TypeError or FormatException.
          final malformedClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            httpClient: MockClient(
              (_) async => http.Response(
                jsonEncode({'id': null, 'url': secretUrl}),
                HttpStatus.ok,
              ),
            ),
          );
          await expectLater(
            malformedClient.createReleaseArtifact(
              artifactPath: file.path,
              appId: 'app-id',
              releaseId: 1,
              arch: 'arm64',
              platform: ReleasePlatform.ios,
              hash: 'abc',
              canSideload: false,
              podfileLockHash: null,
            ),
            throwsA(
              isA<CodePushUploadException>().having(
                (e) => e.toString(),
                'message',
                isNot(contains('grant-secret')),
              ),
            ),
          );

          // Error bodies for symbols, build runs, and speed-test URLs are
          // redacted completely.
          final errorClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            httpClient: MockClient(
              (_) async =>
                  http.Response('Failed: $secretUrl', HttpStatus.badGateway),
            ),
          );
          for (final call in [
            () => errorClient.createReleaseSymbols(
              appId: 'app-id',
              releaseId: 1,
              platform: ReleasePlatform.ios,
              arch: 'arm64',
              format: SymbolsFormat.sbsymbols,
              compression: SymbolsCompression.gzip,
              symbolsPath: file.path,
            ),
            () => errorClient.createBuildRun(
              appId: 'app-id',
              request: CreateBuildRunRequest(
                runId: 'run-1',
                command: BuildRunCommand.patch,
                platform: ReleasePlatform.ios,
                outcome: BuildRunOutcome.succeeded,
                startedAt: DateTime.utc(2026, 12),
                durationMs: 100,
                dryRun: false,
              ),
            ),
            errorClient.getGCPUploadSpeedTestUrl,
            errorClient.getGCPDownloadSpeedTestUrl,
          ]) {
            await expectLater(
              call(),
              throwsA(
                isA<CodePushException>()
                    .having((e) => e.details, 'details', isNull)
                    .having(
                      (e) => e.toString(),
                      'message',
                      isNot(contains('grant-secret')),
                    ),
              ),
            );
          }

          // Speed-test URLs reject insecure HTTP, userinfo, fragment, and
          // malformed JSON without leaking the secret URL.
          for (final badBody in [
            '{"upload_url":"http://insecure.example/test?token=grant-secret"}',
            '{"upload_url":"https://u:grant-secret@storage.example/test"}',
            '{"upload_url":"https://storage.example/test#grant-secret"}',
            '{"upload_url":123,"secret":"grant-secret"}',
            '{"upload_url":"$secretUrl"',
          ]) {
            final client = CodePushClient(
              hostedUri: Uri.parse('https://api.example.com'),
              httpClient: MockClient(
                (_) async => http.Response(badBody, HttpStatus.ok),
              ),
            );
            await expectLater(
              client.getGCPUploadSpeedTestUrl(),
              throwsA(
                isA<CodePushException>().having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('grant-secret')),
                ),
              ),
              reason: badBody,
            );
          }
          for (final badBody in [
            '{"download_url":"http://insecure.example/test?token=grant-secret"}',
            '{"download_url":"$secretUrl"',
          ]) {
            final client = CodePushClient(
              hostedUri: Uri.parse('https://api.example.com'),
              httpClient: MockClient(
                (_) async => http.Response(badBody, HttpStatus.ok),
              ),
            );
            await expectLater(
              client.getGCPDownloadSpeedTestUrl(),
              throwsA(
                isA<CodePushException>().having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('grant-secret')),
                ),
              ),
              reason: badBody,
            );
          }
        },
      );
    });

    group('SelectionV3PublisherApi transport hardening', () {
      late Directory tempDir;
      late File artifact;

      setUp(() {
        tempDir = Directory.systemTemp.createTempSync('v3-sec-');
        artifact = File(p.join(tempDir.path, 'patch.bin'))
          ..writeAsBytesSync([1, 2, 3]);
      });

      tearDown(() => tempDir.deleteSync(recursive: true));

      test(
        'uploadV3PatchArtifact rejects insecure URLs, control chars, '
        'redirects, and oversize receipts (with & without Content-Length)',
        () async {
          var storageCalled = false;
          final client = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            uploadRetryBaseDelay: Duration.zero,
            customHeaders: const {'Authorization': 'Bearer api-secret'},
            uploadHttpClient: MockClient((_) async {
              storageCalled = true;
              return http.Response('', HttpStatus.ok);
            }),
          );

          for (final badUrl in [
            'http://storage.example/upload?token=v3-secret',
            'http://localhost:8080/upload?token=v3-secret',
            'https://storage.example/upload?token=v3\x00secret',
            'https://storage.example/upload?token=%ZZv3-secret',
            'https://u:v3-secret@storage.example/upload',
            'https://storage.example/upload#v3-secret',
          ]) {
            await expectLater(
              client.uploadV3PatchArtifact(badUrl, artifact.path),
              throwsA(
                isA<SelectionV3Exception>().having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('v3-secret')),
                ),
              ),
              reason: badUrl,
            );
          }
          expect(storageCalled, isFalse);

          // Oversize Content-Length rejected without reading body.
          final oversizeHeaderClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            uploadRetryBaseDelay: Duration.zero,
            uploadHttpClient: MockClient.streaming(
              (_, _) async => http.StreamedResponse(
                const Stream.empty(),
                HttpStatus.ok,
                contentLength: selectionV3ControlBytes + 1,
              ),
            ),
          );
          await expectLater(
            oversizeHeaderClient.uploadV3PatchArtifact(
              'https://storage.example/upload?token=v3-secret',
              artifact.path,
            ),
            throwsA(
              isA<CodePushUploadException>().having(
                (e) => e.toString(),
                'message',
                allOf(
                  contains('byte limit'),
                  isNot(contains('v3-secret')),
                ),
              ),
            ),
          );

          // Oversize chunked stream without Content-Length rejected.
          final oversizeStreamClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            uploadRetryBaseDelay: Duration.zero,
            uploadHttpClient: MockClient.streaming(
              (_, _) async => http.StreamedResponse(
                Stream.value(List<int>.filled(selectionV3ControlBytes + 1, 65)),
                HttpStatus.ok,
              ),
            ),
          );
          await expectLater(
            oversizeStreamClient.uploadV3PatchArtifact(
              'https://storage.example/upload?token=v3-secret',
              artifact.path,
            ),
            throwsA(isA<CodePushUploadException>()),
          );

          // Redirect refused without leaking Location or auth headers.
          final redirectClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            uploadRetryBaseDelay: Duration.zero,
            customHeaders: const {'Authorization': 'Bearer api-secret'},
            uploadHttpClient: MockClient((request) async {
              expect(request.followRedirects, isFalse);
              expect(
                request.headers.keys.map((k) => k.toLowerCase()),
                isNot(contains('authorization')),
              );
              return http.Response(
                '',
                HttpStatus.temporaryRedirect,
                headers: const {'Location': 'http://downgrade.example/v3'},
              );
            }),
          );
          await expectLater(
            redirectClient.uploadV3PatchArtifact(
              'https://storage.example/upload?token=v3-secret',
              artifact.path,
            ),
            throwsA(
              isA<CodePushUploadException>().having(
                (e) => e.toString(),
                'message',
                allOf(
                  contains('refused a redirect'),
                  isNot(contains('v3-secret')),
                  isNot(contains('downgrade.example')),
                ),
              ),
            ),
          );
        },
      );

      test(
        'selectionV3 control requests redact HttpException and TlsException '
        'and reject oversize responses',
        () async {
          for (final error in <Exception>[
            const HttpException('failed at https://api.example.com?tok=secret'),
            const TlsException('handshake failed secret'),
            const SocketException('refused secret'),
            http.ClientException('reset secret'),
          ]) {
            final client = CodePushClient(
              hostedUri: Uri.parse('https://api.example.com'),
              httpClient: MockClient((_) async => throw error),
            );
            await expectLater(
              client.getUpdateAuthority(appId: 'app-id', releaseId: 1),
              throwsA(
                isA<CodePushException>().having(
                  (e) => e.toString(),
                  'message',
                  isNot(contains('secret')),
                ),
              ),
            );
          }

          // Oversize control response with Content-Length.
          final headerCapClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            httpClient: MockClient.streaming(
              (_, _) async => http.StreamedResponse(
                const Stream.empty(),
                HttpStatus.ok,
                contentLength: selectionV3ControlBytes + 1,
              ),
            ),
          );
          await expectLater(
            headerCapClient.getUpdateAuthority(appId: 'app-id', releaseId: 1),
            throwsA(isA<SelectionV3Exception>()),
          );

          // Oversize control response without Content-Length.
          final streamCapClient = CodePushClient(
            hostedUri: Uri.parse('https://api.example.com'),
            httpClient: MockClient.streaming(
              (_, _) async => http.StreamedResponse(
                Stream.value(List<int>.filled(selectionV3ControlBytes + 1, 65)),
                HttpStatus.ok,
              ),
            ),
          );
          await expectLater(
            streamCapClient.getUpdateAuthority(appId: 'app-id', releaseId: 1),
            throwsA(isA<SelectionV3Exception>()),
          );
        },
      );
    });
  });
}
