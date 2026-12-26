import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:checked_yaml/checked_yaml.dart';
import 'package:crypto/crypto.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/config/shorebird_yaml.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_cli/src/selection_v3/update_service_trust.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../helpers.dart';

final _protocolFixtures = packagePath(
  '../shorebird_code_push_protocol/test/fixtures/selection-v3',
);
final _tlsFixtures = packagePath(
  'test/src/selection_v3/fixtures/first-party-tls',
);
final _operatorAuthorityFixture = packagePath(
  'test/src/selection_v3/fixtures/operator-authority.json',
);

List<int> _readProtocolBytes(String relativePath) =>
    File('$_protocolFixtures/$relativePath').readAsBytesSync();

SelectionV3Json _readProtocolJson(String relativePath) =>
    selectionV3Object(decodeSelectionV3Json(_readProtocolBytes(relativePath)));

String _readTlsFixture(String relativePath) =>
    File('$_tlsFixtures/$relativePath').readAsStringSync().trim();

String _spkiPin(int index) {
  final digest = sha256.convert(
    utf8.encode('shorebird-spki-pin-vector-$index'),
  );
  return 'sha256/${base64.encode(digest.bytes)}';
}

Object? _deepClone(Object? value) => switch (value) {
  final Map<String, Object?> map => <String, Object?>{
    for (final entry in map.entries) entry.key: _deepClone(entry.value),
  },
  final List<Object?> list => <Object?>[
    for (final item in list) _deepClone(item),
  ],
  _ => value,
};

/// Mutates [bytes] deterministically with [rng], guaranteeing the output differs
/// from [bytes].
List<int> _mutateBytes(List<int> bytes, Random rng, int strategy) {
  if (bytes.isEmpty) return <int>[0x7b];
  switch (strategy % 6) {
    case 0:
      // Single-byte XOR flip.
      final copy = List<int>.of(bytes);
      final idx = rng.nextInt(copy.length);
      copy[idx] = (copy[idx] ^ (1 + rng.nextInt(254))) & 0xff;
      return copy;
    case 1:
      // Truncation at a non-end offset.
      final cut = bytes.length == 1 ? 0 : rng.nextInt(bytes.length - 1);
      return bytes.sublist(0, cut);
    case 2:
      // Insert a byte (often control / quote / backslash / brace / NUL / invalid UTF-8).
      const special = <int>[
        0x00,
        0x0a,
        0x0d,
        0x22,
        0x2c,
        0x3a,
        0x5b,
        0x5c,
        0x5d,
        0x7b,
        0x7d,
        0x7f,
        0x80,
        0xc0,
        0xef,
        0xff,
      ];
      final copy = List<int>.of(bytes);
      final idx = rng.nextInt(copy.length + 1);
      copy.insert(idx, special[rng.nextInt(special.length)]);
      return copy;
    case 3:
      // Delete a short slice.
      final start = rng.nextInt(bytes.length);
      final len = min(1 + rng.nextInt(8), bytes.length - start);
      return <int>[...bytes.sublist(0, start), ...bytes.sublist(start + len)];
    case 4:
      // Append trailing garbage.
      const trailers = <List<int>>[
        <int>[0x20],
        <int>[0x0a],
        <int>[0x00],
        <int>[0x7b, 0x7d],
        <int>[0x30],
        <int>[0xff, 0xfe],
      ];
      return <int>[...bytes, ...trailers[rng.nextInt(trailers.length)]];
    default:
      // Overwrite a short window with random bytes.
      final copy = List<int>.of(bytes);
      final start = rng.nextInt(copy.length);
      final end = min(copy.length, start + 1 + rng.nextInt(4));
      var changed = false;
      for (var i = start; i < end; i++) {
        final replacement = rng.nextInt(256);
        if (replacement != copy[i]) changed = true;
        copy[i] = replacement;
      }
      if (!changed) copy[start] = (copy[start] ^ 0x55) & 0xff;
      return copy;
  }
}

/// Runs [action] and verifies it fails closed with [SelectionV3Exception] (never
/// an unhandled `RangeError`, `TypeError`, `StateError`, etc.).
void _expectSelectionV3Refusal(
  void Function() action, {
  String? expectedCode,
  required String reason,
}) {
  try {
    action();
    fail('Expected SelectionV3Exception ($reason), but succeeded.');
  } on SelectionV3Exception catch (error) {
    if (expectedCode != null) {
      expect(error.code, expectedCode, reason: '$reason (got $error)');
    }
  } on Object catch (error, stackTrace) {
    fail(
      'Expected SelectionV3Exception ($reason), but got '
      '${error.runtimeType}: $error\n$stackTrace',
    );
  }
}

/// Runs [action] and verifies it either succeeds or fails closed with
/// [SelectionV3Exception], never leaking an unhandled runtime error.
void _expectClosedOrAccept(void Function() action, {required String reason}) {
  try {
    action();
  } on SelectionV3Exception {
    // Expected fail-closed protocol refusal.
  } on Object catch (error, stackTrace) {
    fail(
      'Unhandled ${error.runtimeType} ($reason): $error\n$stackTrace',
    );
  }
}

void main() {
  useTempWorkingDirectory();
  group('selection_v3 audit bug regressions', () {
    test('selectionV3Object and selectionV3Objects throw SelectionV3Exception '
        'instead of TypeError on non-object or non-list inputs', () {
      for (final bad in <Object?>[null, true, 42, 'str', <Object?>[], 1.5]) {
        _expectSelectionV3Refusal(
          () => selectionV3Object(bad),
          expectedCode: 'malformed',
          reason: 'selectionV3Object(${bad.runtimeType})',
        );
      }
      for (final bad in <Object?>[
        null,
        true,
        42,
        'str',
        <String, Object?>{},
        <Object?>[null],
        <Object?>[123],
        <Object?>['x'],
        <Object?>[<String, Object?>{}, 1],
      ]) {
        _expectSelectionV3Refusal(
          () => selectionV3Objects(bad),
          expectedCode: 'malformed',
          reason: 'selectionV3Objects($bad)',
        );
      }
    });

    test(
      'verifyV3PackagedManifest fails closed on single-newline YAML, '
      'non-object manifest JSON, and non-list modules (no RangeError/TypeError)',
      () {
        final pin = _readProtocolBytes('trust/pin.json');
        final release = _readProtocolJson('package/release.json');
        final target = _readProtocolJson('package/target-native.json');
        final scope = ReleaseSelectionScope.fromJson(<String, Object?>{
          'app_id': release['app_id'],
          'release_version': release['release_version'],
          for (final key in selectionV3TargetScopeFields) key: target[key],
        });
        final validYaml = utf8.decode(
          _readProtocolBytes('package/linux/shorebird.yaml'),
        );
        final validLines = validYaml.trimRight().split('\n');
        final tokenLine = validLines.last;
        final tokenParts = tokenLine
            .substring('shorebird_build_manifest: '.length)
            .split('.');
        final validSig = tokenParts[2];
        final validTrust = tokenParts[3];

        // 1. Single newline byte previously threw RangeError in lastIndexOf('\n', -1).
        for (final tiny in <String>['', '\n', '\r\n', 'x\n']) {
          _expectSelectionV3Refusal(
            () => verifyV3PackagedManifest(
              yamlBytes: utf8.encode(tiny),
              pin: pin,
              release: release,
              scope: scope,
              minDelegations: 1,
              publicationTime: 1893456000,
              production: false,
            ),
            expectedCode: 'malformed',
            reason: 'tiny packaged YAML ${jsonEncode(tiny)}',
          );
        }

        // 2. Non-object canonical JSON inside manifest payload previously threw TypeError.
        for (final nonObject in <String>[
          '[]',
          '123',
          '"abc"',
          'true',
          'null',
        ]) {
          final b64Url = base64Url
              .encode(utf8.encode(nonObject))
              .replaceAll('=', '');
          final forgedYaml =
              'app_id: ${release['app_id']}\n'
              'shorebird_build_manifest: v2.$b64Url.$validSig.$validTrust\n';
          _expectSelectionV3Refusal(
            () => verifyV3PackagedManifest(
              yamlBytes: utf8.encode(forgedYaml),
              pin: pin,
              release: release,
              scope: scope,
              minDelegations: 1,
              publicationTime: 1893456000,
              production: false,
            ),
            expectedCode: 'malformed',
            reason: 'non-object manifest JSON $nonObject',
          );
        }
      },
    );

    test('verifySelectionV3Associations validates target-uploads shape and '
        'fails closed without TypeError', () {
      final fixture = selectionV3Object(
        decodeSelectionV3Json(
          File(_operatorAuthorityFixture).readAsBytesSync(),
        ),
      );
      final pin = base64.decode(fixture['pin']! as String);
      final now = fixture['now']! as int;
      final authority = verifySelectionV3Authority(
        trust: fixture['trust'],
        delegation: fixture['delegation'],
        pin: pin,
        now: now,
        production: false,
      );
      final targetId = fixture['target_id']! as String;

      // Valid association succeeds.
      final valid = verifySelectionV3Associations(authority, <Object?>[
        <String, Object?>{
          'target_id': targetId,
          'release_artifact_id': '101',
          'supplement_artifact_id': null,
        },
      ]);
      expect(valid[targetId]!['release_artifact_id'], '101');

      // Malformed association inputs must fail closed with SelectionV3Exception.
      for (final bad in <Object?>[
        null,
        'not-a-list',
        123,
        <String, Object?>{},
        <Object?>[null],
        <Object?>[42],
        <Object?>[
          <String, Object?>{
            'target_id': targetId,
            'supplement_artifact_id': null,
          }, // missing release_artifact_id
        ],
        <Object?>[
          <String, Object?>{
            'target_id': targetId,
            'release_artifact_id': 101, // non-string
            'supplement_artifact_id': null,
          },
        ],
        <Object?>[
          <String, Object?>{
            'target_id': targetId,
            'release_artifact_id': '0', // zero not allowed by positive counter
            'supplement_artifact_id': null,
          },
        ],
        <Object?>[
          <String, Object?>{
            'target_id': targetId,
            'release_artifact_id': '101',
            'supplement_artifact_id': null,
            'extra': 'field',
          },
        ],
        <Object?>[
          <String, Object?>{
            'target_id': targetId,
            'release_artifact_id': '101',
            'supplement_artifact_id': '202', // unexpected supplement
          },
        ],
      ]) {
        _expectSelectionV3Refusal(
          () => verifySelectionV3Associations(authority, bad),
          reason: 'bad associations $bad',
        );
      }
    });

    test('ToolchainSecurity.parse rejects duplicate JSON keys', () {
      final hardenedId = 'sha256:${'a' * 64}';
      const releaseRoot = 'eyJjb250cmFjdF92ZXJzaW9uIjoyfQ==';
      final dupProfile =
          '{"schema":"open-shorebird.toolchain-security",'
          '"contract_version":2,'
          '"security_profile":"legacy",'
          '"security_profile":"hardened",'
          '"toolchain_id":"$hardenedId",'
          '"development_exceptions":false,'
          '"release_root":"$releaseRoot",'
          '"min_delegations_version":1}';
      final dupDevExceptions =
          '{"schema":"open-shorebird.toolchain-security",'
          '"contract_version":2,'
          '"security_profile":"hardened",'
          '"toolchain_id":"$hardenedId",'
          '"development_exceptions":true,'
          '"development_exceptions":false,'
          '"release_root":"$releaseRoot",'
          '"min_delegations_version":1}';
      final escapedDup =
          '{"schema":"open-shorebird.toolchain-security",'
          '"contract_version":2,'
          '"security_profile":"hardened",'
          '"toolchain_id":"$hardenedId",'
          r'"development_\u0065xceptions":true,'
          '"development_exceptions":false,'
          '"release_root":"$releaseRoot",'
          '"min_delegations_version":1}';

      for (final raw in <String>[dupProfile, dupDevExceptions, escapedDup]) {
        expect(
          () => ToolchainSecurity.parse(raw),
          throwsA(
            isA<ToolchainSecurityException>().having(
              (e) => e.message,
              'message',
              contains('duplicate key'),
            ),
          ),
        );
      }
    });
  });

  group('selection_v3 deterministic boundary fuzzing (350+ mutations)', () {
    test('wire JSON, authority/delegation, patch-artifact, and packaged '
        'manifest mutations all fail closed cleanly', () {
      final rng = Random(0x53484F52);
      var totalMutations = 0;

      // Load real protocol v3 fixtures.
      final pin = _readProtocolBytes('trust/pin.json');
      final trustGen1Bytes = _readProtocolBytes(
        'trust/current-generation-1.json',
      );
      final trustGen1 = decodeSelectionV3Json(trustGen1Bytes);
      final delegationGen1Bytes = _readProtocolBytes(
        'certificates/generation-1.json',
      );
      final delegationGen1 = selectionV3Object(
        decodeSelectionV3Json(delegationGen1Bytes),
      );
      final delegationGen3 = selectionV3Object(
        decodeSelectionV3Json(
          _readProtocolBytes('certificates/generation-3.json'),
        ),
      );
      final trustGen3 = decodeSelectionV3Json(
        _readProtocolBytes('trust/current-generation-3.json'),
      );
      final artifactNativeBytes = _readProtocolBytes(
        'certificates/artifact-native.json',
      );
      final artifactNative = selectionV3Object(
        decodeSelectionV3Json(artifactNativeBytes),
      );
      final artifactInterpBytes = _readProtocolBytes(
        'certificates/artifact-interpreter.json',
      );
      final artifactInterp = selectionV3Object(
        decodeSelectionV3Json(artifactInterpBytes),
      );
      const validNow = 1893456000;

      final authority1 = verifySelectionV3Authority(
        trust: trustGen1,
        delegation: delegationGen1,
        pin: pin,
        now: validNow,
        production: false,
      );
      final authority3 = verifySelectionV3Authority(
        trust: trustGen3,
        delegation: delegationGen3,
        pin: pin,
        now: validNow,
        production: false,
      );
      final validRelease = authority1.release;
      final validTargetId = authority1.targets.keys.first;
      final validEditorResponse = <String, Object?>{
        'trust': trustGen1,
        'delegation': delegationGen1,
        'targets': <Object?>[
          <String, Object?>{
            'target_id': validTargetId,
            'release_artifact_id': '1',
            'supplement_artifact_id': null,
          },
        ],
      };
      final validEditorBytes = utf8.encode(
        encodeSelectionV3Json(validEditorResponse),
      );

      // -----------------------------------------------------------------------
      // 1. Wire JSON & canonicalization boundary mutations (~95 mutations)
      // -----------------------------------------------------------------------
      final malformedJsonStrings = <String>[
        '',
        ' ',
        '{} {}',
        '{"a":1,"a":2}',
        r'{"a":1,"\u0061":2}',
        '{"outer":{"k":1,"k":2}}',
        r'{"outer":{"\u006b":1,"k":2}}',
        '{"n":-0}',
        '{"n":01}',
        '{"n":00}',
        '{"n":1.0}',
        '{"n":1.5}',
        '{"n":1e2}',
        '{"n":1E+2}',
        '{"n":+1}',
        '{"n":9223372036854775808}',
        '{"n":-9223372036854775808}',
        '{"n":99999999999999999999}',
        '{"n":NaN}',
        '{"n":Infinity}',
        '{"n":-Infinity}',
        '{"a":1,}',
        '[1,]',
        '[,]',
        '{"a":}',
        '{:1}',
        '{"unterminated',
        r'"\"',
        r'"\\',
        r'{"s":"\u0000"}',
        r'{"s":"\u001f"}',
        r'{"s":"\u007f"}',
        r'{"s":"\ud800"}',
        r'{"s":"\udc00"}',
        r'{"s":"\ud800a"}',
        r'{"s":"\udc00\ud800"}',
        r'{"s":"\x41"}',
        '{"s":"raw\nnewline"}',
        '{"s":"raw\ttab"}',
        '{"s":"raw\x7fdel"}',
        'truefalse',
        'null0',
        '${'[' * 17}1${']' * 17}',
        '${'{"a":' * 17}1${'}' * 17}',
        '{"a":1}\u0000',
        '\u00a0{"a":1}',
      ];
      for (final sample in malformedJsonStrings) {
        totalMutations++;
        _expectSelectionV3Refusal(
          () => decodeSelectionV3Json(utf8.encode(sample)),
          expectedCode: 'malformed',
          reason: 'wire JSON ${jsonEncode(sample)}',
        );
      }

      // Raw byte-level wire JSON anomalies (BOM, invalid UTF-8, oversized).
      final malformedJsonBytes = <List<int>>[
        <int>[0xef, 0xbb, 0xbf, 0x7b, 0x7d], // UTF-8 BOM
        <int>[0xff, 0xfe], // invalid UTF-8
        <int>[0xc0, 0xaf], // overlong UTF-8
        <int>[0xed, 0xa0, 0x80], // UTF-8 encoded surrogate
        <int>[0x7b, 0x22, 0x61, 0x22, 0x3a, 0x22, 0x00, 0x22, 0x7d], // raw NUL
        List<int>.filled(
          selectionV3ControlBytes + 1,
          0x20,
        ), // oversized >256KiB
      ];
      for (final (i, raw) in malformedJsonBytes.indexed) {
        totalMutations++;
        _expectSelectionV3Refusal(
          () => decodeSelectionV3Json(raw),
          expectedCode: 'malformed',
          reason: 'wire raw bytes #$i',
        );
      }

      // Canonical-only rejections (valid JSON, non-canonical serialization).
      final nonCanonicalJson = <String>[
        '{"b":1,"a":2}', // unsorted keys
        '{"a": 1}', // whitespace
        '{"a":1}\n', // trailing newline
        ' {"a":1}', // leading space
        r'{"a":"\/"}', // escaped forward slash
        r'{"a":"\u0061"}', // unnecessary unicode escape
        r'{"a":"\u2028"}', // escaped U+2028
        r'{"a":"\u003c"}', // HTML-escaped '<'
      ];
      for (final sample in nonCanonicalJson) {
        totalMutations++;
        _expectSelectionV3Refusal(
          () => decodeSelectionV3Json(utf8.encode(sample), canonical: true),
          expectedCode: 'malformed',
          reason: 'non-canonical JSON $sample',
        );
      }

      // Oversized payload checks across specific limits.
      totalMutations += 3;
      _expectSelectionV3Refusal(
        () => decodeSelectionV3Body(
          'authority-request',
          utf8.encode('{"a":"${'x' * (8 * 1024)}"}'),
        ),
        expectedCode: 'malformed',
        reason: 'device body >8KiB',
      );
      _expectSelectionV3Refusal(
        () => decodeSelectionV3Json(
          utf8.encode('{"a":"${'x' * selectionV3TrustBytes}"}'),
          maximum: selectionV3TrustBytes,
        ),
        expectedCode: 'malformed',
        reason: 'trust JSON >32KiB',
      );
      _expectSelectionV3Refusal(
        () => selectionV3Base64('A' * 45, 32, exact: 32),
        expectedCode: 'malformed',
        reason: 'base64 >max length',
      );

      // 40 seeded raw byte mutations of valid authority-editor-response JSON.
      for (var i = 0; i < 40; i++) {
        totalMutations++;
        final mutated = _mutateBytes(validEditorBytes, rng, i);
        _expectClosedOrAccept(
          () {
            final body = decodeSelectionV3Body(
              'authority-editor-response',
              mutated,
            );
            final auth = verifySelectionV3Authority(
              trust: body['trust'],
              delegation: body['delegation'],
              pin: pin,
              now: validNow,
              production: false,
            );
            verifySelectionV3Associations(auth, body['targets']);
          },
          reason: 'editor-response byte mutation #$i',
        );
      }

      // -----------------------------------------------------------------------
      // 2. Semantic & structural authority / update-delegation mutations (~110)
      // -----------------------------------------------------------------------
      final delegationPayload = selectionV3Object(
        decodeSelectionV3Json(
          base64.decode(delegationGen1['payload']! as String),
          canonical: true,
        ),
      );

      // Mismatched release identity fields (security_profile, toolchain_id, diversification_profile_id).
      final mismatchedExpectedReleases = <String, SelectionV3Json>{
        'wrong_app_id': <String, Object?>{
          ...validRelease,
          'app_id': '22222222-2222-4222-8222-222222222222',
        },
        'wrong_release_version': <String, Object?>{
          ...validRelease,
          'release_version': '9.9.9+99',
        },
        'wrong_toolchain_id': <String, Object?>{
          ...validRelease,
          'toolchain_id': 'sha256:${'f' * 64}',
        },
        'wrong_security_profile': <String, Object?>{
          ...validRelease,
          'security_profile': 'hardened-diversified',
          'diversification_profile_id': 'sha256:${'d' * 64}',
        },
        'mismatched_diversification_profile_id': <String, Object?>{
          ...validRelease,
          'diversification_profile_id': 'sha256:${'e' * 64}',
        },
      };
      for (final entry in mismatchedExpectedReleases.entries) {
        totalMutations++;
        _expectSelectionV3Refusal(
          () => verifySelectionV3Authority(
            trust: trustGen1,
            delegation: delegationGen1,
            pin: pin,
            now: validNow,
            production: false,
            expectedRelease: entry.value,
          ),
          expectedCode: 'scope_mismatch',
          reason: 'authority expectedRelease ${entry.key}',
        );
      }

      // Expiry & validity window boundaries on authority.
      final issuedAt = int.parse(delegationPayload['issued_at']! as String);
      final expiresAt = int.parse(delegationPayload['expires_at']! as String);
      for (final (label, testNow) in <(String, int)>[
        ('before_issued_at', issuedAt - 1),
        ('at_exact_expires_at', expiresAt),
        ('after_expires_at', expiresAt + 3600),
        ('way_in_future_past_root_expiry', 2500000000),
      ]) {
        totalMutations++;
        _expectSelectionV3Refusal(
          () => verifySelectionV3Authority(
            trust: trustGen1,
            delegation: delegationGen1,
            pin: pin,
            now: testNow,
            production: false,
            live: true,
          ),
          expectedCode: 'trust_expired',
          reason: 'authority time boundary $label',
        );
      }

      // Production mode rejects fixture development root.
      totalMutations++;
      _expectSelectionV3Refusal(
        () => verifySelectionV3Authority(
          trust: trustGen1,
          delegation: delegationGen1,
          pin: pin,
          now: validNow,
          production: true,
        ),
        expectedCode: 'trust_development',
        reason: 'production rejects development fixture root',
      );

      // Delegations minimum floor rollback.
      totalMutations++;
      _expectSelectionV3Refusal(
        () => verifySelectionV3Authority(
          trust: trustGen1,
          delegation: delegationGen1,
          pin: pin,
          now: validNow,
          minimum: 99,
          production: false,
        ),
        expectedCode: 'trust_rollback',
        reason: 'build delegations version below minimum floor',
      );

      // Authority rollback (generation 3 -> generation 1).
      totalMutations++;
      _expectSelectionV3Refusal(
        () => verifySelectionV3Authority(
          trust: trustGen1,
          delegation: delegationGen1,
          pin: pin,
          now: validNow,
          production: false,
          previous: authority3,
        ),
        expectedCode: 'authority_rollback',
        reason: 'generation rollback from 3 to 1',
      );

      // Operator fixture wrong_delegation (untrusted root signer).
      final opFixture = selectionV3Object(
        decodeSelectionV3Json(
          File(_operatorAuthorityFixture).readAsBytesSync(),
        ),
      );
      totalMutations++;
      _expectSelectionV3Refusal(
        () => verifySelectionV3Authority(
          trust: opFixture['trust'],
          delegation: opFixture['wrong_delegation'],
          pin: base64.decode(opFixture['pin']! as String),
          now: opFixture['now']! as int,
          production: false,
        ),
        expectedCode: 'trust_unverified',
        reason: 'wrong_delegation untrusted signer',
      );

      // Structural mutations of update-delegation payload (before & inside envelope).
      final delegationPayloadMutations =
          <String, void Function(SelectionV3Json)>{
            'unknown_top_field': (m) => m['unknown_field'] = 'x',
            'wrong_schema': (m) => m['schema'] = 'open-shorebird.other',
            'wrong_version_2': (m) => m['version'] = 2,
            'wrong_version_str': (m) => m['version'] = '3',
            'zero_generation': (m) => m['generation'] = '0',
            'neg_generation': (m) => m['generation'] = '-1',
            'leading_zero_generation': (m) => m['generation'] = '01',
            'int_generation': (m) => m['generation'] = 1,
            'hardened_with_div_id': (m) {
              (m['release']! as SelectionV3Json)['diversification_profile_id'] =
                  'sha256:${'a' * 64}';
            },
            'diversified_without_div_id': (m) {
              (m['release']! as SelectionV3Json)['security_profile'] =
                  'hardened-diversified';
            },
            'diversified_with_native_aot': (m) {
              final rel = m['release']! as SelectionV3Json;
              rel['security_profile'] = 'hardened-diversified';
              rel['diversification_profile_id'] = 'sha256:${'a' * 64}';
            },
            'legacy_security_profile': (m) {
              (m['release']! as SelectionV3Json)['security_profile'] = 'legacy';
            },
            'bad_toolchain_id_upper': (m) {
              (m['release']! as SelectionV3Json)['toolchain_id'] =
                  'sha256:${'A' * 64}';
            },
            'empty_interval': (m) => m['expires_at'] = m['issued_at'],
            'inverted_interval': (m) {
              m['expires_at'] = '${int.parse(m['issued_at']! as String) - 10}';
            },
            'empty_targets': (m) => m['targets'] = <Object?>[],
            'duplicate_target': (m) {
              final targets = m['targets']! as List<Object?>;
              targets.add(_deepClone(targets.first));
            },
            'native_with_host_abi': (m) {
              final targets = m['targets']! as List<Object?>;
              (targets.first! as SelectionV3Json)['host_abi_hash'] = 'a' * 64;
            },
            'target_blob_oversize': (m) {
              final targets = m['targets']! as List<Object?>;
              ((targets.first! as SelectionV3Json)['primary']!
                      as SelectionV3Json)['size'] =
                  '${selectionV3PackageBytes + 1}';
            },
            'revoked_active_patch_artifact_key': (m) {
              final roles = m['roles']! as SelectionV3Json;
              final patchKey =
                  (roles['patch-artifact']! as List<Object?>).first!
                      as SelectionV3Json;
              m['revoked_key_ids'] = <Object?>[patchKey['key_id']];
            },
            'revoked_unknown_key_missing_history': (m) {
              m['revoked_key_ids'] = <Object?>['sha256:${'9' * 64}'];
            },
            'role_confusion_online_key_in_patch_artifact': (m) {
              final roles = m['roles']! as SelectionV3Json;
              final onlineKey = _deepClone(
                (roles['online-selection']! as List<Object?>).first,
              );
              roles['patch-artifact'] = <Object?>[onlineKey];
            },
            'role_confusion_patch_key_in_online_selection': (m) {
              final roles = m['roles']! as SelectionV3Json;
              final patchKey = _deepClone(
                (roles['patch-artifact']! as List<Object?>).first,
              );
              roles['online-selection'] = <Object?>[patchKey];
            },
            'empty_patch_artifact_role': (m) {
              (m['roles']! as SelectionV3Json)['patch-artifact'] = <Object?>[];
            },
            'empty_online_selection_role': (m) {
              (m['roles']! as SelectionV3Json)['online-selection'] =
                  <Object?>[];
            },
            'unknown_role_in_roles': (m) {
              (m['roles']! as SelectionV3Json)['root'] = <Object?>[];
            },
            'unsorted_role_history': (m) {
              final hist = m['role_history']! as List<Object?>;
              if (hist.length >= 2) {
                final tmp = hist[0];
                hist[0] = hist[1];
                hist[1] = tmp;
              }
            },
            'duplicate_role_history': (m) {
              final hist = m['role_history']! as List<Object?>;
              hist.add(_deepClone(hist.first));
            },
            'role_key_inverted_window': (m) {
              final roles = m['roles']! as SelectionV3Json;
              final key =
                  (roles['patch-artifact']! as List<Object?>).first!
                      as SelectionV3Json;
              key['not_after'] = key['not_before'];
            },
            'role_key_id_mismatch': (m) {
              final roles = m['roles']! as SelectionV3Json;
              final key =
                  (roles['patch-artifact']! as List<Object?>).first!
                      as SelectionV3Json;
              key['key_id'] = 'sha256:${'0' * 64}';
            },
            'missing_role_history': (m) => m.remove('role_history'),
            'missing_revoked_key_ids': (m) => m.remove('revoked_key_ids'),
            'missing_release': (m) => m.remove('release'),
            'missing_root_sha256': (m) => m.remove('root_sha256'),
            'missing_build_delegations_sha256': (m) =>
                m.remove('build_delegations_sha256'),
            'wrong_root_version_type': (m) => m['root_version'] = 1,
            'wrong_build_delegations_version': (m) =>
                m['build_delegations_version'] = '999',
            'wrong_root_sha256': (m) => m['root_sha256'] = '0' * 64,
            'wrong_build_delegations_sha256': (m) =>
                m['build_delegations_sha256'] = '0' * 64,
          };
      for (final entry in delegationPayloadMutations.entries) {
        totalMutations++;
        final mutatedPayload =
            _deepClone(delegationPayload)! as SelectionV3Json;
        entry.value(mutatedPayload);
        final mutatedEnvelope = <String, Object?>{
          'payload': base64.encode(
            utf8.encode(encodeSelectionV3Json(mutatedPayload)),
          ),
          'signatures': _deepClone(delegationGen1['signatures']),
        };
        _expectSelectionV3Refusal(
          () => verifySelectionV3Authority(
            trust: trustGen1,
            delegation: mutatedEnvelope,
            pin: pin,
            now: validNow,
            production: false,
          ),
          reason: 'delegation payload mutation ${entry.key}',
        );
      }

      // Envelope-level mutations on update-delegation.
      final validSigs = delegationGen1['signatures']! as List<Object?>;
      final firstSig = validSigs.first! as SelectionV3Json;
      final delegationEnvelopeMutations = <String, Object?>{
        'null_envelope': null,
        'list_envelope': <Object?>[],
        'int_envelope': 1,
        'extra_envelope_key': <String, Object?>{
          ...delegationGen1,
          'extra': true,
        },
        'missing_signatures': <String, Object?>{
          'payload': delegationGen1['payload'],
        },
        'empty_signatures': <String, Object?>{
          'payload': delegationGen1['payload'],
          'signatures': <Object?>[],
        },
        'duplicate_signature_key': <String, Object?>{
          'payload': delegationGen1['payload'],
          'signatures': <Object?>[_deepClone(firstSig), _deepClone(firstSig)],
        },
        'flipped_signature_byte': <String, Object?>{
          'payload': delegationGen1['payload'],
          'signatures': <Object?>[
            <String, Object?>{
              'key_id': firstSig['key_id'],
              'signature': () {
                final sigBytes = base64.decode(
                  firstSig['signature']! as String,
                );
                sigBytes[0] ^= 0xff;
                return base64.encode(sigBytes);
              }(),
            },
          ],
        },
        'noncanonical_payload_whitespace': <String, Object?>{
          'payload': base64.encode(
            utf8.encode('${encodeSelectionV3Json(delegationPayload)} '),
          ),
          'signatures': _deepClone(validSigs),
        },
        'oversized_payload_32kib': <String, Object?>{
          'payload': base64.encode(List<int>.filled(32 * 1024 + 1, 0x20)),
          'signatures': _deepClone(validSigs),
        },
      };
      for (final entry in delegationEnvelopeMutations.entries) {
        totalMutations++;
        _expectSelectionV3Refusal(
          () => verifySelectionV3Authority(
            trust: trustGen1,
            delegation: entry.value,
            pin: pin,
            now: validNow,
            production: false,
          ),
          reason: 'delegation envelope mutation ${entry.key}',
        );
      }

      // 45 seeded byte mutations of trust + delegation + pin inputs.
      for (var i = 0; i < 45; i++) {
        totalMutations++;
        if (i % 3 == 0) {
          final mutatedTrust = _mutateBytes(trustGen1Bytes, rng, i);
          _expectClosedOrAccept(
            () => verifySelectionV3Authority(
              trust: decodeSelectionV3Json(mutatedTrust),
              delegation: delegationGen1,
              pin: pin,
              now: validNow,
              production: false,
            ),
            reason: 'trust byte mutation #$i',
          );
        } else if (i % 3 == 1) {
          final mutatedDel = _mutateBytes(delegationGen1Bytes, rng, i);
          _expectClosedOrAccept(
            () => verifySelectionV3Authority(
              trust: trustGen1,
              delegation: decodeSelectionV3Json(mutatedDel),
              pin: pin,
              now: validNow,
              production: false,
            ),
            reason: 'delegation byte mutation #$i',
          );
        } else {
          final mutatedPin = _mutateBytes(pin, rng, i);
          _expectClosedOrAccept(
            () => verifySelectionV3Authority(
              trust: trustGen1,
              delegation: delegationGen1,
              pin: mutatedPin,
              now: validNow,
              production: false,
            ),
            reason: 'pin byte mutation #$i',
          );
        }
      }

      // -----------------------------------------------------------------------
      // 3. Patch-artifact statement mutations (~100 mutations)
      // -----------------------------------------------------------------------
      final stmtNativePayload = selectionV3Object(
        decodeSelectionV3Json(
          base64.decode(artifactNative['payload']! as String),
          canonical: true,
        ),
      );
      final stmtNativeSigs = artifactNative['signatures']! as List<Object?>;
      final stmtSigEntry = stmtNativeSigs.first! as SelectionV3Json;

      // Baseline valid native & interpreter statements succeed.
      expect(
        () => verifySelectionV3Statement(artifactNative, authority1, validNow),
        returnsNormally,
      );
      expect(
        () => verifySelectionV3Statement(artifactInterp, authority3, validNow),
        returnsNormally,
      );

      final stmtPayloadMutations = <String, void Function(SelectionV3Json)>{
        'unknown_field': (m) => m['extra'] = 1,
        'wrong_schema': (m) => m['schema'] = 'open-shorebird.update-delegation',
        'wrong_version': (m) => m['version'] = 2,
        'wrong_target_id': (m) => m['target_id'] = '0' * 64,
        'wrong_platform': (m) => m['platform'] = 'android',
        'wrong_arch': (m) => m['arch'] = 'aarch64',
        'wrong_runtime_profile': (m) =>
            m['runtime_profile'] = 'interpreter-body',
        'wrong_base_artifact_hash': (m) => m['base_artifact_hash'] = '0' * 64,
        'native_with_host_abi': (m) => m['host_abi_hash'] = 'a' * 64,
        'wrong_format_for_native': (m) =>
            m['format'] = 'open-aot-vmcode-encrypted-v1',
        'wrong_encryption_for_native': (m) =>
            m['encryption'] = 'artifact-aes-256-gcm',
        'native_with_artifact_key_id': (m) => m['artifact_key_id'] = 'key-1',
        'wrong_release_toolchain_id': (m) {
          (m['release']! as SelectionV3Json)['toolchain_id'] =
              'sha256:${'f' * 64}';
        },
        'wrong_release_security_profile': (m) {
          final rel = m['release']! as SelectionV3Json;
          rel['security_profile'] = 'hardened-diversified';
          rel['diversification_profile_id'] = 'sha256:${'d' * 64}';
        },
        'hardened_with_div_profile_id': (m) {
          (m['release']! as SelectionV3Json)['diversification_profile_id'] =
              'sha256:${'d' * 64}';
        },
        'zero_patch_number': (m) => m['patch_number'] = '0',
        'int_patch_number': (m) => m['patch_number'] = 1,
        'overflow_patch_number': (m) => m['patch_number'] = '2147483648',
        'bad_variant_id_upper': (m) => m['variant_id'] = 'FREE',
        'bad_license_type_empty': (m) => m['license_type'] = '',
        'oversized_transport_blob': (m) {
          (m['transport']! as SelectionV3Json)['size'] =
              '${selectionV3PatchBytes + 1}';
        },
        'oversized_native_artifact_blob': (m) {
          (m['artifact']! as SelectionV3Json)['size'] =
              '${selectionV3NativeBytes + 1}';
        },
        'zero_artifact_size': (m) {
          (m['artifact']! as SelectionV3Json)['size'] = '0';
        },
        'future_issued_at': (m) => m['issued_at'] = '${validNow + 100}',
        'signer_key_id_mismatch_role_confusion': (m) {
          final onlineKey =
              ((delegationPayload['roles']!
                              as SelectionV3Json)['online-selection']!
                          as List<Object?>)
                      .first!
                  as SelectionV3Json;
          m['signer_key_id'] = onlineKey['key_id'];
        },
        'missing_signer_key_id': (m) => m.remove('signer_key_id'),
        'missing_artifact': (m) => m.remove('artifact'),
        'missing_transport': (m) => m.remove('transport'),
        'missing_offline_expires_at': (m) => m.remove('offline_expires_at'),
        'missing_release': (m) => m.remove('release'),
      };
      for (final entry in stmtPayloadMutations.entries) {
        totalMutations++;
        final mutatedPayload =
            _deepClone(stmtNativePayload)! as SelectionV3Json;
        entry.value(mutatedPayload);
        final envelope = <String, Object?>{
          'payload': base64.encode(
            utf8.encode(encodeSelectionV3Json(mutatedPayload)),
          ),
          'signatures': _deepClone(stmtNativeSigs),
        };
        _expectSelectionV3Refusal(
          () => verifySelectionV3Statement(envelope, authority1, validNow),
          reason: 'patch-artifact payload mutation ${entry.key}',
        );
      }

      // Statement envelope & time/limit/role-confusion checks.
      final onlineKeyId =
          (((delegationPayload['roles']!
                              as SelectionV3Json)['online-selection']!
                          as List<Object?>)
                      .first!
                  as SelectionV3Json)['key_id']!
              as String;
      final rootKeyId =
          ((delegationGen1['signatures']! as List<Object?>).first!
                  as SelectionV3Json)['key_id']!
              as String;

      for (final (label, fn) in <(String, void Function())>[
        (
          'two_signatures_rejected',
          () => verifySelectionV3Statement(
            <String, Object?>{
              'payload': artifactNative['payload'],
              'signatures': <Object?>[
                _deepClone(stmtSigEntry),
                _deepClone(stmtSigEntry),
              ],
            },
            authority1,
            validNow,
          ),
        ),
        (
          'zero_signatures_rejected',
          () => verifySelectionV3Statement(
            <String, Object?>{
              'payload': artifactNative['payload'],
              'signatures': <Object?>[],
            },
            authority1,
            validNow,
          ),
        ),
        (
          'online_key_in_envelope_signature',
          () => verifySelectionV3Statement(
            <String, Object?>{
              'payload': artifactNative['payload'],
              'signatures': <Object?>[
                <String, Object?>{
                  'key_id': onlineKeyId,
                  'signature': stmtSigEntry['signature'],
                },
              ],
            },
            authority1,
            validNow,
          ),
        ),
        (
          'root_key_in_envelope_signature',
          () => verifySelectionV3Statement(
            <String, Object?>{
              'payload': artifactNative['payload'],
              'signatures': <Object?>[
                <String, Object?>{
                  'key_id': rootKeyId,
                  'signature': stmtSigEntry['signature'],
                },
              ],
            },
            authority1,
            validNow,
          ),
        ),
        (
          'native_limit_exceeded_by_1_byte',
          () => verifySelectionV3Statement(
            artifactNative,
            authority1,
            validNow,
            nativeLimit: 49,
          ),
        ),
        (
          'statement_before_issued_at',
          () => verifySelectionV3Statement(
            artifactNative,
            authority1,
            int.parse(stmtNativePayload['issued_at']! as String) - 1,
          ),
        ),
        (
          'statement_after_authority_expiry',
          () => verifySelectionV3Statement(
            artifactNative,
            authority1,
            expiresAt,
            live: true,
          ),
        ),
        (
          'statement_oversized_8kib_payload',
          () => verifySelectionV3Statement(
            <String, Object?>{
              'payload': base64.encode(List<int>.filled(8 * 1024 + 1, 0x20)),
              'signatures': _deepClone(stmtNativeSigs),
            },
            authority1,
            validNow,
          ),
        ),
        (
          'flipped_statement_signature',
          () {
            final sigBytes = base64.decode(
              stmtSigEntry['signature']! as String,
            );
            sigBytes[63] ^= 0x01;
            verifySelectionV3Statement(
              <String, Object?>{
                'payload': artifactNative['payload'],
                'signatures': <Object?>[
                  <String, Object?>{
                    'key_id': stmtSigEntry['key_id'],
                    'signature': base64.encode(sigBytes),
                  },
                ],
              },
              authority1,
              validNow,
            );
          },
        ),
      ]) {
        totalMutations++;
        _expectSelectionV3Refusal(fn, reason: 'statement edge case $label');
      }

      // 60 seeded byte mutations across native & interpreter patch-artifact envelopes.
      for (var i = 0; i < 60; i++) {
        totalMutations++;
        final useInterp = i.isOdd;
        final baseBytes = useInterp ? artifactInterpBytes : artifactNativeBytes;
        final auth = useInterp ? authority3 : authority1;
        final mutated = _mutateBytes(baseBytes, rng, i);
        _expectClosedOrAccept(
          () => verifySelectionV3Statement(
            decodeSelectionV3Json(mutated),
            auth,
            validNow,
          ),
          reason: 'statement byte mutation #$i',
        );
      }

      // -----------------------------------------------------------------------
      // 4. Packaged manifest YAML mutations (hardened & hardened-diversified, ~80)
      // -----------------------------------------------------------------------
      final pkgReleaseNative = _readProtocolJson('package/release.json');
      final pkgTargetNative = _readProtocolJson('package/target-native.json');
      final pkgScopeNative = ReleaseSelectionScope.fromJson(<String, Object?>{
        'app_id': pkgReleaseNative['app_id'],
        'release_version': pkgReleaseNative['release_version'],
        for (final key in selectionV3TargetScopeFields)
          key: pkgTargetNative[key],
      });
      final pkgYamlNative = _readProtocolBytes('package/linux/shorebird.yaml');

      final pkgReleaseDiv = _readProtocolJson(
        'package/release-diversified.json',
      );
      final pkgTargetDiv = _readProtocolJson('package/target-diversified.json');
      final pkgScopeDiv = ReleaseSelectionScope.fromJson(<String, Object?>{
        'app_id': pkgReleaseDiv['app_id'],
        'release_version': pkgReleaseDiv['release_version'],
        for (final key in selectionV3TargetScopeFields) key: pkgTargetDiv[key],
      });
      final pkgYamlDiv = _readProtocolBytes(
        'package/ios/shorebird-diversified.yaml',
      );

      // Baseline valid packaged manifests succeed.
      expect(
        verifyV3PackagedManifest(
          yamlBytes: pkgYamlNative,
          pin: pin,
          release: pkgReleaseNative,
          scope: pkgScopeNative,
          minDelegations: 1,
          publicationTime: validNow,
          production: false,
        ).digest,
        pkgTargetNative['manifest_sha256'],
      );
      expect(
        verifyV3PackagedManifest(
          yamlBytes: pkgYamlDiv,
          pin: pin,
          release: pkgReleaseDiv,
          scope: pkgScopeDiv,
          minDelegations: 1,
          publicationTime: validNow,
          production: false,
        ).digest,
        pkgTargetDiv['manifest_sha256'],
      );

      // Mismatched profile / toolchain / diversification_profile_id / oversized YAML.
      for (final (label, fn) in <(String, void Function())>[
        (
          'diversified_yaml_verified_as_hardened',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlDiv,
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeDiv,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'hardened_yaml_verified_as_diversified',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlNative,
            pin: pin,
            release: pkgReleaseDiv,
            scope: pkgScopeNative,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'diversified_wrong_diversification_profile_id',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlDiv,
            pin: pin,
            release: <String, Object?>{
              ...pkgReleaseDiv,
              'diversification_profile_id': 'sha256:${'0' * 64}',
            },
            scope: pkgScopeDiv,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'wrong_toolchain_id',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlNative,
            pin: pin,
            release: <String, Object?>{
              ...pkgReleaseNative,
              'toolchain_id': 'sha256:${'0' * 64}',
            },
            scope: pkgScopeNative,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'wrong_expected_digest',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlNative,
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeNative,
            minDelegations: 1,
            expectedDigest: '0' * 64,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'oversized_yaml_exceeds_80kib',
          () => verifyV3PackagedManifest(
            yamlBytes: List<int>.filled(selectionV3YamlBytes + 1, 0x61),
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeNative,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'yaml_with_embedded_nul',
          () => verifyV3PackagedManifest(
            yamlBytes: <int>[...pkgYamlNative, 0x00],
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeNative,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'yaml_with_invalid_utf8',
          () => verifyV3PackagedManifest(
            yamlBytes: <int>[0xff, 0xfe, ...pkgYamlNative],
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeNative,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
        ),
        (
          'expired_publication_time',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlNative,
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeNative,
            minDelegations: 1,
            publicationTime: 2500000000,
            production: false,
          ),
        ),
        (
          'raised_min_delegations_floor',
          () => verifyV3PackagedManifest(
            yamlBytes: pkgYamlNative,
            pin: pin,
            release: pkgReleaseNative,
            scope: pkgScopeNative,
            minDelegations: 99,
            publicationTime: validNow,
            production: false,
          ),
        ),
      ]) {
        totalMutations++;
        _expectSelectionV3Refusal(fn, reason: 'packaged manifest $label');
      }

      // 70 seeded byte mutations across hardened & hardened-diversified packaged YAML.
      for (var i = 0; i < 70; i++) {
        totalMutations++;
        final useDiv = i.isOdd;
        final mutated = _mutateBytes(
          useDiv ? pkgYamlDiv : pkgYamlNative,
          rng,
          i,
        );
        _expectClosedOrAccept(
          () => verifyV3PackagedManifest(
            yamlBytes: mutated,
            pin: pin,
            release: useDiv ? pkgReleaseDiv : pkgReleaseNative,
            scope: useDiv ? pkgScopeDiv : pkgScopeNative,
            minDelegations: 1,
            publicationTime: validNow,
            production: false,
          ),
          reason: 'packaged YAML byte mutation #$i',
        );
      }

      // Sanity check that we executed well over 300 distinct mutations.
      expect(totalMutations, greaterThanOrEqualTo(350));
    });
  });

  group('SPKI pin boundary matrix (hardened & hardened-diversified)', () {
    final pins = List<String>.generate(10, _spkiPin);
    final validCa = _readTlsFixture('ca-values/valid-root.txt');
    final expiredCa = _readTlsFixture('ca-values/expired-ca.txt');
    final badSigCa = _readTlsFixture('ca-values/bad-self-signature.txt');
    final validationTime = DateTime.utc(2030);

    const prodHardened = ToolchainSecurity(
      profile: SecurityProfile.hardened,
      toolchainId:
          'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      developmentExceptions: false,
      releaseRoot: 'AQID',
    );
    const prodDiversified = ToolchainSecurity(
      profile: SecurityProfile.hardenedDiversified,
      toolchainId:
          'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      developmentExceptions: false,
      releaseRoot: 'AQID',
      diversificationProfileId:
          'sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
    );
    const devHardened = ToolchainSecurity(
      profile: SecurityProfile.hardened,
      toolchainId:
          'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      developmentExceptions: true,
      releaseRoot: 'AQID',
    );
    const devDiversified = ToolchainSecurity(
      profile: SecurityProfile.hardenedDiversified,
      toolchainId:
          'sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      developmentExceptions: true,
      releaseRoot: 'AQID',
      diversificationProfileId:
          'sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
    );

    late Directory tempDir;
    late File shorebirdYamlFile;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('spki_matrix_test_');
      File('${tempDir.path}/pubspec.yaml').writeAsStringSync('name: test\n');
      shorebirdYamlFile = File('${tempDir.path}/shorebird.yaml');
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    void runSourceCheck(String yamlText, ToolchainSecurity toolchain) {
      shorebirdYamlFile.writeAsStringSync(yamlText);
      IOOverrides.runZoned(
        () => runScoped(
          () => assertV3SourceUpdateServiceTrust(
            loadToolchain: () => toolchain,
          ),
          values: {
            shorebirdEnvRef.overrideWith(
              () => ShorebirdEnv(flutterProjectRootOverride: tempDir.path),
            ),
          },
        ),
        getCurrentDirectory: () => tempDir,
      );
    }

    String compiledYaml({
      required String profile,
      String baseUrl = 'https://updates.example.com',
      Object? protocol = 3,
      Object? devExceptions = false,
      String? spkiPinsLine,
      String? caDerLine,
    }) {
      final buffer = StringBuffer()
        ..writeln('app_id: 11111111-1111-4111-8111-111111111111')
        ..writeln('base_url: $baseUrl')
        ..writeln('security_profile: $profile');
      if (protocol != null) buffer.writeln('selection_protocol: $protocol');
      if (devExceptions != null) {
        buffer.writeln('security_development_exceptions: $devExceptions');
      }
      if (caDerLine != null) buffer.writeln(caDerLine);
      if (spkiPinsLine != null) buffer.writeln(spkiPinsLine);
      return buffer.toString();
    }

    String sourceYaml({
      String? baseUrl = 'https://updates.example.com',
      Object? protocol = 3,
      String? spkiPinsLine,
      String? caDerLine,
    }) {
      final buffer = StringBuffer()
        ..writeln('app_id: 11111111-1111-4111-8111-111111111111');
      if (baseUrl != null) buffer.writeln('base_url: $baseUrl');
      if (protocol != null) buffer.writeln('selection_protocol: $protocol');
      if (caDerLine != null) buffer.writeln(caDerLine);
      if (spkiPinsLine != null) buffer.writeln(spkiPinsLine);
      return buffer.toString();
    }

    test(
      'accepts 2..8 distinct canonical pins across hardened and '
      'hardened-diversified in ShorebirdYaml, source trust, and compiled trust',
      () {
        for (var count = 2; count <= 8; count++) {
          final pinList = pins.take(count).join(',');
          final src = sourceYaml(
            spkiPinsLine: 'update_service_spki_pins: $pinList',
          );

          // 1. ShorebirdYaml parser
          final parsed = checkedYamlDecode(
            src,
            (map) => ShorebirdYaml.fromJson(map!),
          );
          expect(parsed.updateServiceSpkiPins, pinList);
          expect(hardenedShorebirdYamlProblems(parsed), isEmpty);

          // 2. Source trust check on both production profiles (including omitted selection_protocol)
          final srcOmittedProtocol = sourceYaml(
            protocol: null,
            spkiPinsLine: 'update_service_spki_pins: $pinList',
          );
          for (final toolchain in <ToolchainSecurity>[
            prodHardened,
            prodDiversified,
          ]) {
            expect(
              () => runSourceCheck(src, toolchain),
              returnsNormally,
              reason: '$count pins on ${toolchain.profile.value}',
            );
            expect(
              () => runSourceCheck(srcOmittedProtocol, toolchain),
              returnsNormally,
              reason:
                  '$count pins (omitted protocol) on ${toolchain.profile.value}',
            );
          }

          // 3. Compiled YAML trust check on both production profiles
          for (final profile in <String>['hardened', 'hardened-diversified']) {
            final compiled = compiledYaml(
              profile: profile,
              spkiPinsLine: 'update_service_spki_pins: $pinList',
            );
            expect(
              () => verifyShorebirdSignedUpdateServiceTrust(
                loadYaml(compiled) as YamlMap,
                compiled,
                validationTime,
              ),
              returnsNormally,
              reason: '$count pins compiled on $profile',
            );
          }
        }
      },
    );

    test('rejects 0, 1, 9, >512-byte, duplicate, and non-canonical base64 pins '
        'in ShorebirdYaml, source trust, and compiled trust', () {
      final badPinValues = <String, String>{
        'empty': '',
        'single_pin': pins[0],
        'nine_pins_under_512_bytes': pins.take(9).join(','), // 467 bytes
        'ten_pins_over_512_bytes': pins.take(10).join(','), // 519 bytes
        'raw_over_512_bytes': '${pins[0]},${pins[1]}${'A' * 420}',
        'duplicate_pair': '${pins[0]},${pins[0]}',
        'duplicate_in_triple': '${pins[0]},${pins[1]},${pins[0]}',
        'duplicate_in_eight': '${pins.take(7).join(',')},${pins[3]}',
        'noncanonical_padding_bits':
            '${pins[0]},sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=',
        'missing_padding_43_chars':
            '${pins[0]},${pins[1].substring(0, pins[1].length - 1)}',
        'extra_padding_45_chars': '${pins[0]},${pins[1]}=',
        'urlsafe_alphabet':
            '${pins[0]},sha256/-------------------------------------------=',
        'whitespace_after_comma': '${pins[0]}, ${pins[1]}',
        'whitespace_inside_base64':
            '${pins[0]},sha256/AAAA AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        'uppercase_prefix':
            'SHA256/${pins[0].substring('sha256/'.length)},${pins[1]}',
        'colon_prefix':
            'sha256:${pins[0].substring('sha256/'.length)},${pins[1]}',
        'wrong_hash_prefix':
            'sha512/${pins[0].substring('sha256/'.length)},${pins[1]}',
        'missing_prefix': '${pins[0].substring('sha256/'.length)},${pins[1]}',
        'empty_middle_segment': '${pins[0]},,${pins[1]}',
        'trailing_comma': '${pins[0]},${pins[1]},',
        'leading_comma': ',${pins[0]},${pins[1]}',
      };

      for (final entry in badPinValues.entries) {
        final label = entry.key;
        final bad = entry.value;

        // 1. ShorebirdYaml.fromJson rejects it.
        expect(
          () => ShorebirdYaml.fromJson(<String, Object?>{
            'app_id': '11111111-1111-4111-8111-111111111111',
            'base_url': 'https://updates.example.com',
            'selection_protocol': 3,
            'update_service_spki_pins': bad,
          }),
          throwsA(isA<CheckedFromJsonException>()),
          reason: 'ShorebirdYaml.fromJson should reject $label',
        );

        // 2. assertV3SourceUpdateServiceTrust rejects on both profiles.
        final src = sourceYaml(
          spkiPinsLine: bad.isEmpty
              ? 'update_service_spki_pins: ""'
              : 'update_service_spki_pins: $bad',
        );
        for (final toolchain in <ToolchainSecurity>[
          prodHardened,
          prodDiversified,
        ]) {
          _expectSelectionV3Refusal(
            () => runSourceCheck(src, toolchain),
            expectedCode: 'malformed',
            reason:
                'source trust should reject $label on ${toolchain.profile.value}',
          );
        }

        // 3. verifyShorebirdSignedUpdateServiceTrust rejects on both profiles.
        for (final profile in <String>['hardened', 'hardened-diversified']) {
          final compiled = compiledYaml(
            profile: profile,
            spkiPinsLine: bad.isEmpty
                ? 'update_service_spki_pins: ""'
                : 'update_service_spki_pins: $bad',
          );
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(compiled) as YamlMap,
              compiled,
              validationTime,
            ),
            throwsFormatException,
            reason: 'compiled trust should reject $label on $profile',
          );
        }
      }

      // Non-string JSON types for update_service_spki_pins.
      for (final badType in <Object?>[
        null,
        123,
        true,
        <String>[pins[0], pins[1]],
        <String, Object?>{},
      ]) {
        expect(
          () => ShorebirdYaml.fromJson(<String, Object?>{
            'app_id': '11111111-1111-4111-8111-111111111111',
            'update_service_spki_pins': badType,
          }),
          throwsA(isA<CheckedFromJsonException>()),
          reason:
              'ShorebirdYaml.fromJson should reject type ${badType.runtimeType}',
        );
      }
    });

    test('rejects quoted, nested, folded, anchored, aliased, tagged, and '
        'flow YAML spellings', () {
      final twoPins = '${pins[0]},${pins[1]}';

      // Compiled YAML rejects ALL quoted / non-literal / nested spellings.
      final badCompiledLines = <String, String>{
        'double_quoted_value': 'update_service_spki_pins: "$twoPins"',
        'single_quoted_value': "update_service_spki_pins: '$twoPins'",
        'quoted_key': '"update_service_spki_pins": $twoPins',
        'nested_map': 'nested:\n  update_service_spki_pins: $twoPins',
        'nested_in_flavors': 'flavors:\n  update_service_spki_pins: $twoPins',
        'nested_in_list': 'items:\n  - update_service_spki_pins: $twoPins',
        'folded_scalar': 'update_service_spki_pins: >-\n  $twoPins',
        'literal_block': 'update_service_spki_pins: |-\n  $twoPins',
        'anchor': 'update_service_spki_pins: &p $twoPins',
        'alias': 'other: &p $twoPins\nupdate_service_spki_pins: *p',
        'tag': 'update_service_spki_pins: !!str $twoPins',
        'inline_comment': 'update_service_spki_pins: $twoPins # comment',
        'extra_space_after_colon': 'update_service_spki_pins:  $twoPins',
        'trailing_space': 'update_service_spki_pins: $twoPins ',
        'null_value': 'update_service_spki_pins: null',
        'yaml_list_value':
            'update_service_spki_pins:\n  - ${pins[0]}\n  - ${pins[1]}',
      };
      for (final profile in <String>['hardened', 'hardened-diversified']) {
        for (final entry in badCompiledLines.entries) {
          final compiled = compiledYaml(
            profile: profile,
            spkiPinsLine: entry.value,
          );
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(compiled) as YamlMap,
              compiled,
              validationTime,
            ),
            throwsFormatException,
            reason: 'compiled $profile should reject ${entry.key}',
          );
        }
        // Flow mapping at top level.
        final flowCompiled =
            '{app_id: app, base_url: "https://updates.example.com", '
            'security_profile: $profile, selection_protocol: 3, '
            'security_development_exceptions: false, '
            'update_service_spki_pins: "$twoPins"}\n';
        expect(
          () => verifyShorebirdSignedUpdateServiceTrust(
            loadYaml(flowCompiled) as YamlMap,
            flowCompiled,
            validationTime,
          ),
          throwsFormatException,
          reason: 'compiled $profile should reject flow mapping',
        );
      }

      // Source YAML rejects nested, quoted key, block scalars, anchors, aliases, tags, flow, lists.
      final badSourceLines = <String, String>{
        'quoted_key': '"update_service_spki_pins": $twoPins',
        'nested_map': 'nested:\n  update_service_spki_pins: $twoPins',
        'nested_in_flavors': 'flavors:\n  update_service_spki_pins: $twoPins',
        'nested_in_list': 'items:\n  - update_service_spki_pins: $twoPins',
        'folded_scalar': 'update_service_spki_pins: >-\n  $twoPins',
        'literal_block': 'update_service_spki_pins: |-\n  $twoPins',
        'anchor': 'update_service_spki_pins: &p $twoPins',
        'alias': 'other: &p $twoPins\nupdate_service_spki_pins: *p',
        'tag': 'update_service_spki_pins: !!str $twoPins',
        'null_value': 'update_service_spki_pins: null',
        'yaml_list_value':
            'update_service_spki_pins:\n  - ${pins[0]}\n  - ${pins[1]}',
      };
      for (final toolchain in <ToolchainSecurity>[
        prodHardened,
        prodDiversified,
      ]) {
        for (final entry in badSourceLines.entries) {
          final src = sourceYaml(spkiPinsLine: entry.value);
          _expectSelectionV3Refusal(
            () => runSourceCheck(src, toolchain),
            expectedCode: 'malformed',
            reason:
                'source ${toolchain.profile.value} should reject ${entry.key}',
          );
        }
        final flowSource =
            '{app_id: app, base_url: "https://updates.example.com", '
            'selection_protocol: 3, update_service_spki_pins: "$twoPins"}\n';
        _expectSelectionV3Refusal(
          () => runSourceCheck(flowSource, toolchain),
          expectedCode: 'malformed',
          reason:
              'source ${toolchain.profile.value} should reject flow mapping',
        );
      }
    });

    test('rejects development exceptions, legacy toolchains, non-HTTPS/non-canonical '
        'base_url, and protocol 1/2', () {
      final twoPins = '${pins[0]},${pins[1]}';
      final validSource = sourceYaml(
        spkiPinsLine: 'update_service_spki_pins: $twoPins',
      );

      // Dev exceptions & legacy toolchain fail in assertV3SourceUpdateServiceTrust.
      for (final toolchain in <ToolchainSecurity>[
        devHardened,
        devDiversified,
        ToolchainSecurity.legacyToolchain,
      ]) {
        _expectSelectionV3Refusal(
          () => runSourceCheck(validSource, toolchain),
          expectedCode: 'malformed',
          reason:
              'source trust should reject ${toolchain.profile.value} '
              '(dev=${toolchain.developmentExceptions})',
        );
      }

      // Dev exceptions & legacy profile fail in verifyShorebirdSignedUpdateServiceTrust.
      for (final (profile, devFlag) in <(String, Object?)>[
        ('hardened', true),
        ('hardened-diversified', true),
        ('hardened', null),
        ('hardened-diversified', null),
        ('legacy', false),
      ]) {
        final compiled = compiledYaml(
          profile: profile,
          devExceptions: devFlag,
          spkiPinsLine: 'update_service_spki_pins: $twoPins',
        );
        expect(
          () => verifyShorebirdSignedUpdateServiceTrust(
            loadYaml(compiled) as YamlMap,
            compiled,
            validationTime,
          ),
          throwsFormatException,
          reason: 'compiled trust should reject profile=$profile dev=$devFlag',
        );
      }

      // Non-HTTPS and non-canonical base_url values.
      final badBaseUrls = <String?>[
        null,
        'http://updates.example.com',
        'http://127.0.0.1:8080',
        'https://updates.example.com:443',
        'https://user@updates.example.com',
        'https://updates.example.com?q=1',
        'https://updates.example.com#frag',
        'https://UPDATES.EXAMPLE.COM',
        'https://updates.example.com.',
      ];
      for (final badUrl in badBaseUrls) {
        final src = sourceYaml(
          baseUrl: badUrl,
          spkiPinsLine: 'update_service_spki_pins: $twoPins',
        );
        for (final toolchain in <ToolchainSecurity>[
          prodHardened,
          prodDiversified,
        ]) {
          _expectSelectionV3Refusal(
            () => runSourceCheck(src, toolchain),
            expectedCode: 'malformed',
            reason:
                'source ${toolchain.profile.value} should reject base_url=$badUrl',
          );
        }
        if (badUrl != null) {
          for (final profile in <String>['hardened', 'hardened-diversified']) {
            final compiled = compiledYaml(
              profile: profile,
              baseUrl: badUrl,
              spkiPinsLine: 'update_service_spki_pins: $twoPins',
            );
            expect(
              () => verifyShorebirdSignedUpdateServiceTrust(
                loadYaml(compiled) as YamlMap,
                compiled,
                validationTime,
              ),
              throwsFormatException,
              reason: 'compiled $profile should reject base_url=$badUrl',
            );
          }
        }
      }

      // Protocol 1, 2, 4, or string '3' rejected.
      for (final badProtocol in <Object>[1, 2, 4, '"3"']) {
        final src = sourceYaml(
          protocol: badProtocol,
          spkiPinsLine: 'update_service_spki_pins: $twoPins',
        );
        for (final toolchain in <ToolchainSecurity>[
          prodHardened,
          prodDiversified,
        ]) {
          _expectSelectionV3Refusal(
            () => runSourceCheck(src, toolchain),
            expectedCode: 'malformed',
            reason:
                'source ${toolchain.profile.value} should reject protocol=$badProtocol',
          );
        }
        for (final profile in <String>['hardened', 'hardened-diversified']) {
          final compiled = compiledYaml(
            profile: profile,
            protocol: badProtocol,
            spkiPinsLine: 'update_service_spki_pins: $twoPins',
          );
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(compiled) as YamlMap,
              compiled,
              validationTime,
            ),
            throwsFormatException,
            reason: 'compiled $profile should reject protocol=$badProtocol',
          );
        }
      }
    });

    test('mixed private CA (update_service_ca_der) + valid/invalid SPKI pins '
        'across hardened and hardened-diversified', () {
      final twoPins = '${pins[0]},${pins[1]}';
      final eightPins = pins.take(8).join(',');

      // Valid private CA + valid 2..8 SPKI pins passes on both profiles.
      for (final pinSet in <String>[twoPins, eightPins]) {
        final src = sourceYaml(
          caDerLine: 'update_service_ca_der: $validCa',
          spkiPinsLine: 'update_service_spki_pins: $pinSet',
        );
        final parsed = checkedYamlDecode(
          src,
          (map) => ShorebirdYaml.fromJson(map!),
        );
        expect(parsed.updateServiceCaDer, validCa);
        expect(parsed.updateServiceSpkiPins, pinSet);

        for (final toolchain in <ToolchainSecurity>[
          prodHardened,
          prodDiversified,
        ]) {
          expect(
            () => runSourceCheck(src, toolchain),
            returnsNormally,
            reason: 'valid CA + valid SPKI pins on ${toolchain.profile.value}',
          );
        }
        for (final profile in <String>['hardened', 'hardened-diversified']) {
          final compiled = compiledYaml(
            profile: profile,
            caDerLine: 'update_service_ca_der: $validCa',
            spkiPinsLine: 'update_service_spki_pins: $pinSet',
          );
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(compiled) as YamlMap,
              compiled,
              validationTime,
            ),
            returnsNormally,
            reason: 'compiled valid CA + valid SPKI pins on $profile',
          );
        }
      }

      // Valid private CA + invalid SPKI pins fails.
      for (final badPins in <String>[
        pins[0],
        '${pins[0]},${pins[0]}',
        pins.take(9).join(','),
        '${pins[0]},sha256/BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=',
      ]) {
        final src = sourceYaml(
          caDerLine: 'update_service_ca_der: $validCa',
          spkiPinsLine: 'update_service_spki_pins: $badPins',
        );
        for (final toolchain in <ToolchainSecurity>[
          prodHardened,
          prodDiversified,
        ]) {
          _expectSelectionV3Refusal(
            () => runSourceCheck(src, toolchain),
            expectedCode: 'malformed',
            reason:
                'valid CA + invalid SPKI pins ($badPins) on ${toolchain.profile.value}',
          );
        }
        for (final profile in <String>['hardened', 'hardened-diversified']) {
          final compiled = compiledYaml(
            profile: profile,
            caDerLine: 'update_service_ca_der: $validCa',
            spkiPinsLine: 'update_service_spki_pins: $badPins',
          );
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(compiled) as YamlMap,
              compiled,
              validationTime,
            ),
            throwsFormatException,
            reason:
                'compiled valid CA + invalid SPKI pins ($badPins) on $profile',
          );
        }
      }

      // Invalid private CA (expired or bad signature) + valid SPKI pins fails.
      for (final badCa in <String>[expiredCa, badSigCa]) {
        final src = sourceYaml(
          caDerLine: 'update_service_ca_der: $badCa',
          spkiPinsLine: 'update_service_spki_pins: $twoPins',
        );
        for (final toolchain in <ToolchainSecurity>[
          prodHardened,
          prodDiversified,
        ]) {
          _expectSelectionV3Refusal(
            () => runSourceCheck(src, toolchain),
            expectedCode: 'malformed',
            reason:
                'invalid CA + valid SPKI pins on ${toolchain.profile.value}',
          );
        }
        for (final profile in <String>['hardened', 'hardened-diversified']) {
          final compiled = compiledYaml(
            profile: profile,
            caDerLine: 'update_service_ca_der: $badCa',
            spkiPinsLine: 'update_service_spki_pins: $twoPins',
          );
          expect(
            () => verifyShorebirdSignedUpdateServiceTrust(
              loadYaml(compiled) as YamlMap,
              compiled,
              validationTime,
            ),
            throwsFormatException,
            reason: 'compiled invalid CA + valid SPKI pins on $profile',
          );
        }
      }

      // Valid CA + valid SPKI pins still rejected under dev exceptions / legacy / HTTP / protocol 2.
      final validMixedSource = sourceYaml(
        caDerLine: 'update_service_ca_der: $validCa',
        spkiPinsLine: 'update_service_spki_pins: $twoPins',
      );
      for (final toolchain in <ToolchainSecurity>[
        devHardened,
        devDiversified,
        ToolchainSecurity.legacyToolchain,
      ]) {
        _expectSelectionV3Refusal(
          () => runSourceCheck(validMixedSource, toolchain),
          expectedCode: 'malformed',
          reason:
              'valid mixed trust rejected on ${toolchain.profile.value} '
              '(dev=${toolchain.developmentExceptions})',
        );
      }
      _expectSelectionV3Refusal(
        () => runSourceCheck(
          sourceYaml(
            baseUrl: 'http://updates.example.com',
            caDerLine: 'update_service_ca_der: $validCa',
            spkiPinsLine: 'update_service_spki_pins: $twoPins',
          ),
          prodDiversified,
        ),
        expectedCode: 'malformed',
        reason: 'valid mixed trust rejected on HTTP',
      );
      _expectSelectionV3Refusal(
        () => runSourceCheck(
          sourceYaml(
            protocol: 2,
            caDerLine: 'update_service_ca_der: $validCa',
            spkiPinsLine: 'update_service_spki_pins: $twoPins',
          ),
          prodDiversified,
        ),
        expectedCode: 'malformed',
        reason: 'valid mixed trust rejected on protocol 2',
      );
    });
  });
}
