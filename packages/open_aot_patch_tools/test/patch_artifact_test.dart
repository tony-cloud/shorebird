import 'dart:convert';
import 'dart:io';

import 'package:open_aot_patch_tools/open_aot_patch_tools.dart';
import 'package:test/test.dart';

void main() {
  const key = [
    0,
    1,
    2,
    3,
    4,
    5,
    6,
    7,
    8,
    9,
    10,
    11,
    12,
    13,
    14,
    15,
    16,
    17,
    18,
    19,
    20,
    21,
    22,
    23,
    24,
    25,
    26,
    27,
    28,
    29,
    30,
    31,
  ];
  const wrongKey = [
    31,
    30,
    29,
    28,
    27,
    26,
    25,
    24,
    23,
    22,
    21,
    20,
    19,
    18,
    17,
    16,
    15,
    14,
    13,
    12,
    11,
    10,
    9,
    8,
    7,
    6,
    5,
    4,
    3,
    2,
    1,
    0,
  ];
  const nonce = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];

  PatchMetadata metadata({
    String? offlineExpiresAt,
    String targetOs = 'windows',
    String runtimeMode = runtimeModeNativeAot,
    String? bytecodeProfileId,
  }) => PatchMetadata(
    appId: 'app.test',
    appBuildId: '1.0.0+1',
    baseFlavorId: 'free',
    baseLicenseType: 'free',
    flavorId: 'pro',
    licenseType: 'pro',
    sdkHash: 'sdk',
    baseSnapshotHash: 'base',
    patchSnapshotHash: 'patch',
    targetOs: targetOs,
    targetArch: 'x64',
    runtimeMode: runtimeMode,
    obfuscationMapHash: 'obfuscated',
    offlineExpiresAt: offlineExpiresAt,
    bytecodeProfileId: bytecodeProfileId,
  );

  group('bytecode_profile_id (contract v3)', () {
    final profileId = 'sha256:${'ab' * 32}';

    EncryptedPatchArtifact encrypt(PatchMetadata metadata) => encryptArtifact(
      artifact: linkArtifacts(
        baseSnapshot: const [],
        patchSnapshot: utf8.encode('bytecode'),
        metadata: metadata,
        forceFullSnapshot: true,
      ),
      keyId: 'test-key',
      key: key,
      nonce: nonce,
    );

    test('is omitted from canonical envelopes and their AAD', () {
      final canonical = metadata(
        runtimeMode: runtimeModeDartBytecodeInterpreter,
      );
      expect(canonical.toJson().containsKey('bytecode_profile_id'), isFalse);
      final encrypted = encrypt(canonical);
      final json = encrypted.toJson();
      expect(
        (json['metadata']! as Map).containsKey('bytecode_profile_id'),
        isFalse,
      );
      expect(
        (json['encryption']! as Map)['aad_sha256'],
        sha256Hex(utf8.encode(canonicalJson(canonical.toJson()))),
      );
    });

    test('is written, round-trips and is authenticated when set', () {
      final profiled = metadata(
        runtimeMode: runtimeModeDartBytecodeInterpreter,
        bytecodeProfileId: profileId,
      );
      final encrypted = encrypt(profiled);
      final json = jsonDecode(jsonEncode(encrypted.toJson())) as Map;
      expect((json['metadata'] as Map)['bytecode_profile_id'], profileId);
      final decoded = EncryptedPatchArtifact.fromJson(json.cast());
      expect(decoded.metadata.bytecodeProfileId, profileId);
      expect(
        utf8.decode(decoded.decrypt(key).reconstruct(const [])),
        'bytecode',
      );

      // Removing or changing it changes the AAD, so decryption fails.
      for (final change in <void Function(Map<String, Object?>)>[
        (m) => m.remove('bytecode_profile_id'),
        (m) => m['bytecode_profile_id'] = 'sha256:${'cd' * 32}',
      ]) {
        final tampered = jsonDecode(jsonEncode(encrypted.toJson())) as Map;
        change((tampered['metadata'] as Map).cast());
        expect(
          () => EncryptedPatchArtifact.fromJson(tampered.cast()).decrypt(key),
          throwsFormatException,
        );
      }
    });

    test('rejects a malformed id', () {
      for (final value in <Object?>[
        null,
        '',
        'sha256:${'AB' * 32}',
        'sha256:${'ab' * 31}',
        'ab' * 32,
        7,
      ]) {
        final json = metadata().toJson()..['bytecode_profile_id'] = value;
        expect(
          () => PatchMetadata.fromJson(json),
          throwsFormatException,
          reason: '$value',
        );
      }
    });
  });

  test('encrypts and decrypts flavor-aware patch payloads', () {
    final base = utf8.encode('free');
    final patch = utf8.encode('pro');
    final artifact = linkArtifacts(
      baseSnapshot: base,
      patchSnapshot: patch,
      metadata: metadata(),
    );
    final encrypted = encryptArtifact(
      artifact: artifact,
      keyId: 'test-key',
      key: key,
      nonce: nonce,
    );

    verifyMetadata(encrypted.metadata, flavorId: 'pro', licenseType: 'pro');
    verifyMetadata(
      encrypted.metadata,
      baseFlavorId: 'free',
      baseLicenseType: 'free',
      flavorId: 'pro',
      licenseType: 'pro',
    );
    expect(encrypted.decrypt(key).reconstruct(base), patch);
  });

  test('wrong AES key fails before payload is accepted', () {
    final artifact = linkArtifacts(
      baseSnapshot: utf8.encode('free'),
      patchSnapshot: utf8.encode('pro'),
      metadata: metadata(),
    );
    final encrypted = encryptArtifact(
      artifact: artifact,
      keyId: 'test-key',
      key: key,
      nonce: nonce,
    );

    expect(() => encrypted.decrypt(wrongKey), throwsFormatException);
  });

  test('wrong flavor metadata is rejected', () {
    final artifact = linkArtifacts(
      baseSnapshot: utf8.encode('free'),
      patchSnapshot: utf8.encode('pro'),
      metadata: metadata(),
    );
    final encrypted = encryptArtifact(
      artifact: artifact,
      keyId: 'test-key',
      key: key,
      nonce: nonce,
    );

    expect(
      () => verifyMetadata(
        encrypted.metadata,
        flavorId: 'free',
        licenseType: 'pro',
      ),
      throwsStateError,
    );
  });

  test('wrong base flavor metadata is rejected', () {
    final artifact = linkArtifacts(
      baseSnapshot: utf8.encode('free'),
      patchSnapshot: utf8.encode('pro'),
      metadata: metadata(),
    );
    final encrypted = encryptArtifact(
      artifact: artifact,
      keyId: 'test-key',
      key: key,
      nonce: nonce,
    );

    expect(
      () => verifyMetadata(
        encrypted.metadata,
        baseFlavorId: 'enterprise',
        baseLicenseType: 'free',
        flavorId: 'pro',
        licenseType: 'pro',
      ),
      throwsStateError,
    );
  });

  test('offline expiry is authenticated metadata and enforced', () {
    final expiresAt = DateTime.utc(2030).toIso8601String();
    final expiredAt = DateTime.utc(2031);
    final artifact = linkArtifacts(
      baseSnapshot: utf8.encode('free'),
      patchSnapshot: utf8.encode('pro'),
      metadata: metadata(offlineExpiresAt: expiresAt),
    );
    final encrypted = encryptArtifact(
      artifact: artifact,
      keyId: 'test-key',
      key: key,
      nonce: nonce,
    );

    expect(encrypted.metadata.toJson()['offline_expires_at'], expiresAt);
    expect(
      shouldRemoveInstalledPatchOffline(
        encrypted.metadata,
        now: DateTime.utc(2029),
      ),
      isFalse,
    );
    expect(
      shouldRemoveInstalledPatchOffline(encrypted.metadata, now: expiredAt),
      isTrue,
    );
    expect(
      () => verifyMetadata(
        encrypted.metadata,
        flavorId: 'pro',
        licenseType: 'pro',
        now: expiredAt,
      ),
      throwsStateError,
    );
    verifyMetadata(
      encrypted.metadata,
      flavorId: 'pro',
      licenseType: 'pro',
      now: expiredAt,
      allowExpired: true,
    );
  });

  group('P4 interpreter envelope', () {
    const expiry = '2030-01-01T00:10:00.987654321Z';
    const plaintext = 'public DEVELOPMENT-ONLY bytecode payload bytes';
    final fixtureKey = readKey(
      '96678e5da07a44ce3d5390310d3e014a0d0e10b68159ecbba241bf8e52bd9ce2',
    );
    final file = File(
      '../shorebird_code_push_protocol/test/fixtures/selection-v3/content/'
      'interpreter-artifact.json',
    );
    late List<int> bytes;
    late String source;

    setUp(() {
      bytes = file.readAsBytesSync();
      source = utf8.decode(bytes);
    });

    test(
      'authenticates the frozen bytes and preserves the original expiry',
      () {
        expect(
          sha256Hex(bytes),
          'd7895ecc743c39ca2d6fd941ed1884c73104ca1970eb357709bd43dd9b8ab51f',
        );
        final envelope = EncryptedPatchArtifact.fromBytes(bytes);
        expect(envelope.metadata.appBuildId, '1.0-汉e\u0301/<>&\u2028\u2029\\"');
        expect(envelope.metadata.offlineExpiresAt, expiry);
        expect(utf8.decode(envelope.decrypt(fixtureKey).payload), plaintext);
        expect(utf8.encode(canonicalJson(envelope.toJson())), bytes);
      },
    );

    test('authenticates alternate JSON escapes and layout', () {
      final alternative = source
          .replaceFirst('"metadata":{', r'"\u006detadata" : {')
          .replaceFirst('1.0-汉e\u0301/', r'1.0-\u6c49e\u0301\/')
          .replaceFirst('LbECgFD/', r'LbECgFD\/')
          .replaceFirst(
            'fixture-content-key',
            r'fixture-content-key\ud83d\ude00',
          );
      final parsed = EncryptedPatchArtifact.fromBytes(
        utf8.encode(' \r\n$alternative\t'),
      );
      expect(parsed.keyId, 'fixture-content-key\u{1f600}');
      expect(utf8.decode(parsed.decrypt(fixtureKey).payload), plaintext);
    });

    test('dump-blobs rejects mixed formats before writing output', () async {
      final directory = Directory.systemTemp.createTempSync('aot_formats_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final input = File('${directory.path}/input.json');
      final output = File('${directory.path}/output.bin');
      const sentinel = 'existing contents';
      output.writeAsStringSync(sentinel);
      final encoded = base64Encode(utf8.encode(plaintext));
      final mixed =
          '${source.substring(0, source.length - 1)},"payload_base64":"$encoded"';
      const plainFormat = '"$artifactFormat"';
      for (final (artifact, error) in [
        (
          '$mixed,"format":$plainFormat}',
          'Malformed patch artifact JSON envelope',
        ),
        (
          '$mixed,${r'"\u0066ormat"'}:$plainFormat}',
          'Malformed patch artifact JSON envelope',
        ),
        (
          '${mixed.replaceFirst('"$encryptedArtifactFormat"', plainFormat)}}',
          'Unexpected field for patch artifact format',
        ),
      ]) {
        input.writeAsStringSync(artifact);
        final failure = await _runToolExpectFailure([
          'dump-blobs',
          '--input=${input.path}',
          '--output=${output.path}',
          '--now=2029-01-01T00:00:00Z',
        ]);
        expect(failure.stderr, contains(error));
        expect(output.readAsStringSync(), sentinel);
      }
    });

    test('rejects ambiguous or malformed wire strings before decrypting', () {
      final variants = [
        source.replaceFirst('"app_id":', r'"\u0061pp_id":"x","app_id":'),
        source.replaceFirst('"metadata":{', '"metadata":{"format":"x",'),
        source.replaceFirst('"metadata":{', '"metadata":{"unknown":"x",'),
        source.replaceFirst('"key_id":', r'"\u006bey_id":"x","key_id":'),
        source.replaceFirst('"format":', r'"\u0066ormat":"x","format":'),
        source.replaceFirst(
          '"reconstructed_size":46',
          '"reconstructed_size":046',
        ),
        source.replaceFirst(
          '"reconstructed_size":46',
          '"reconstructed_size":46.0',
        ),
        '$source{}',
        '\ufeff$source',
        for (final invalid in [
          r'\ud800',
          r'\udc00',
          r'\ud800\u0041',
          r'\u0000',
          r'\u007f',
          r'\n',
          r'\q',
          '\u0000',
        ])
          source.replaceFirst('fixture-content-key', invalid),
      ];
      for (final invalid in variants) {
        expect(
          () => EncryptedPatchArtifact.fromBytes(utf8.encode(invalid)),
          throwsFormatException,
        );
      }
      final prefix = source.indexOf('fixture-content-key');
      final suffix = prefix + 'fixture-content-key'.length;
      for (final invalid in [
        [0xc0, 0x80], // Overlong encoding.
        [0xed, 0xa0, 0x80], // UTF-8-encoded surrogate.
        [0xf4, 0x90, 0x80, 0x80], // Above the scalar range.
        [0xf0, 0x9f], // Truncated sequence.
      ]) {
        expect(
          () => EncryptedPatchArtifact.fromBytes([
            ...bytes.take(prefix),
            ...invalid,
            ...bytes.skip(suffix),
          ]),
          throwsFormatException,
        );
      }
    });

    test('compares valid UTC calendar values at microsecond resolution', () {
      for (final (suffix, micros) in [
        ('', 0),
        ('.1', 100000),
        ('.123456', 123456),
        ('.1234567', 123456),
        ('.987654321', 987654),
      ]) {
        final timestamp = '2030-01-01T00:10:00${suffix}Z';
        final parsed = EncryptedPatchArtifact.fromBytes(
          utf8.encode(source.replaceFirst(expiry, timestamp)),
        );
        final deadline = DateTime.utc(
          2030,
          1,
          1,
          0,
          10,
        ).add(Duration(microseconds: micros));
        expect(parsed.metadata.offlineExpiresAt, timestamp);
        expect(parsed.metadata.offlineExpiresAtDateTime, deadline);
        expect(
          parsed.metadata.isOfflineExpired(
            now: deadline.subtract(const Duration(microseconds: 1)),
          ),
          isFalse,
        );
        expect(parsed.metadata.isOfflineExpired(now: deadline), isTrue);
      }
      for (final timestamp in [
        '1970-01-01T00:00:00Z',
        '2400-02-29T23:59:59.000000001Z',
        '9999-12-31T23:59:59.999999999Z',
      ]) {
        final parsed = EncryptedPatchArtifact.fromBytes(
          utf8.encode(source.replaceFirst(expiry, timestamp)),
        );
        expect(parsed.metadata.offlineExpiresAt, timestamp);
      }
      for (final timestamp in [
        '1969-12-31T23:59:59.999999999Z',
        '2030-01-01T00:10:00.9876543210Z',
        '2030-01-01T00:10:00.98765432xZ',
        '2030-01-01T00:10:00.Z',
        '2030-01-01T00:10:00+00:00',
        '2030-01-01t00:10:00z',
        '2100-02-29T00:00:00Z',
        '9999-12-31T23:59:60Z',
        '10000-01-01T00:00:00Z',
      ]) {
        expect(
          () => EncryptedPatchArtifact.fromBytes(
            utf8.encode(source.replaceFirst(expiry, timestamp)),
          ),
          throwsFormatException,
          reason: timestamp,
        );
      }
    });

    test('rejects an altered AAD or tag', () {
      for (final changed in [
        source.replaceFirst(expiry, '2030-01-01T00:10:00.987654320Z'),
        source.replaceFirst(
          '4v5CwiT1YA81XR5h7HgxNA==',
          'Av5CwiT1YA81XR5h7HgxNA==',
        ),
      ]) {
        final parsed = EncryptedPatchArtifact.fromBytes(utf8.encode(changed));
        expect(() => parsed.decrypt(fixtureKey), throwsFormatException);
      }
    });
  });

  test('artifact json round trips', () {
    final base = utf8.encode('free');
    final patch = utf8.encode('pro');
    final artifact = linkArtifacts(
      baseSnapshot: base,
      patchSnapshot: patch,
      metadata: metadata(),
    );
    final decoded = PatchArtifact.fromJson(
      (jsonDecode(jsonEncode(artifact.toJson())) as Map).cast(),
    );

    expect(decoded.metadata.flavorId, 'pro');
    expect(decoded.reconstruct(base), patch);
  });

  test('artifact json rejects payload hash mismatch', () {
    final artifact = linkArtifacts(
      baseSnapshot: utf8.encode('free'),
      patchSnapshot: utf8.encode('pro'),
      metadata: metadata(),
    ).toJson()..['payload_sha256'] = 'not-the-real-hash';

    expect(() => PatchArtifact.fromJson(artifact), throwsFormatException);
  });

  test('binary diff payload reconstructs patch snapshot', () {
    final base = List<int>.filled(1024, 7);
    final patch = List<int>.of(base)
      ..[512] = 9
      ..[513] = 10;
    final artifact = linkArtifacts(
      baseSnapshot: base,
      patchSnapshot: patch,
      metadata: metadata(),
    );

    expect(artifact.payloadKind, payloadKindBinaryDiff);
    expect(artifact.payload.length, lessThan(patch.length));
    expect(artifact.reconstruct(base), patch);
  });

  test('full snapshot mode keeps payload directly loadable', () {
    final base = List<int>.filled(1024, 7);
    final patch = List<int>.of(base)..[512] = 9;
    final artifact = linkArtifacts(
      baseSnapshot: base,
      patchSnapshot: patch,
      metadata: metadata(),
      forceFullSnapshot: true,
    );

    expect(artifact.payloadKind, payloadKindFullSnapshot);
    expect(artifact.payload, patch);
    expect(artifact.reconstruct(base), patch);
  });

  test('interpreter runtime keeps payload directly loadable', () {
    final base = List<int>.filled(1024, 7);
    final patch = List<int>.of(base)..[512] = 9;
    final artifact = linkArtifacts(
      baseSnapshot: base,
      patchSnapshot: patch,
      metadata: metadata(
        targetOs: 'ios',
        runtimeMode: runtimeModeDartBytecodeInterpreter,
      ),
    );

    expect(artifact.payloadKind, payloadKindFullSnapshot);
    expect(artifact.payload, patch);
    expect(artifact.reconstruct(base), patch);
  });

  test('iOS native AOT metadata is not App Store-safe', () {
    final iosNative = metadata(targetOs: 'ios');

    expect(iosNative.runtimeMode, runtimeModeNativeAot);
    expect(iosNative.requiresRuntimeExecutableMapping, isTrue);
    expect(iosNative.isIosAppStoreSafe, isFalse);
    expect(
      () => verifyMetadata(
        iosNative,
        flavorId: 'pro',
        licenseType: 'pro',
        requireIosAppStoreSafe: true,
      ),
      throwsStateError,
    );
  });

  test('iOS interpreter metadata satisfies the App Store safety gate', () {
    final iosInterpreter = metadata(
      targetOs: 'ios',
      runtimeMode: runtimeModeDartBytecodeInterpreter,
    );

    expect(iosInterpreter.requiresRuntimeExecutableMapping, isFalse);
    expect(iosInterpreter.isIosAppStoreSafe, isTrue);
    verifyMetadata(
      iosInterpreter,
      flavorId: 'pro',
      licenseType: 'pro',
      requireIosAppStoreSafe: true,
    );
  });

  test('dynamic modules runtime metadata is rejected', () {
    final dynamicModules = metadata(runtimeMode: 'dart-dynamic-modules');

    expect(
      () => verifyMetadata(
        dynamicModules,
        flavorId: 'pro',
        licenseType: 'pro',
      ),
      throwsStateError,
    );
    expect(
      () => dynamicModules.requiresRuntimeExecutableMapping,
      throwsStateError,
    );
  });

  test('cli links encrypts verifies and dumps compact patch', () async {
    final tempDir = Directory.systemTemp.createTempSync(
      'open_aot_patch_tools.',
    );
    try {
      final baseFile = File('${tempDir.path}/base.vmcode')
        ..writeAsBytesSync(List<int>.filled(1024, 7));
      final patchBytes = List<int>.filled(1024, 7)..[512] = 9;
      final patchFile = File('${tempDir.path}/patch.vmcode')
        ..writeAsBytesSync(patchBytes);
      final artifactFile = File('${tempDir.path}/patch.json');
      final encryptedFile = File('${tempDir.path}/patch.enc.json');
      final reconstructedFile = File('${tempDir.path}/reconstructed.vmcode');
      const keyHex =
          '000102030405060708090a0b0c0d0e0f'
          '101112131415161718191a1b1c1d1e1f';
      const nonceHex = '000102030405060708090a0b';

      await _runTool([
        'link',
        '--base=${baseFile.path}',
        '--patch=${patchFile.path}',
        '--output=${artifactFile.path}',
        '--app-id=app.test',
        '--app-build-id=1.0.0+1',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--sdk-hash=sdk',
        '--target-os=windows',
        '--target-arch=x64',
      ]);
      final artifactJson = readJsonFile(artifactFile);
      expect(artifactJson['payload_kind'], payloadKindBinaryDiff);

      await _runTool([
        'link',
        '--base=${baseFile.path}',
        '--patch=${patchFile.path}',
        '--output=${artifactFile.path}',
        '--app-id=app.test',
        '--app-build-id=1.0.0+1',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--sdk-hash=sdk',
        '--target-os=windows',
        '--target-arch=x64',
        '--full-snapshot=true',
        '--offline-expires-at=2030-01-01T00:00:00Z',
      ]);
      final fullArtifactJson = readJsonFile(artifactFile);
      expect(fullArtifactJson['payload_kind'], payloadKindFullSnapshot);
      expect(
        (fullArtifactJson['metadata']! as Map)['offline_expires_at'],
        '2030-01-01T00:00:00.000Z',
      );

      await _runTool([
        'encrypt',
        '--input=${artifactFile.path}',
        '--output=${encryptedFile.path}',
        '--key-id=test-key',
        '--key-hex=$keyHex',
        '--nonce-hex=$nonceHex',
      ]);

      await _runTool([
        'verify',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--artifact-sha256=${sha256Hex(encryptedFile.readAsBytesSync())}',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--base=${baseFile.path}',
        '--now=2029-01-01T00:00:00Z',
      ]);

      await _runToolExpectFailure([
        'verify',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--base=${baseFile.path}',
        '--now=2031-01-01T00:00:00Z',
      ]);

      await _runToolExpectFailure([
        'verify',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--artifact-sha256=bad',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--base=${baseFile.path}',
      ]);

      await _runTool([
        'link',
        '--base=${baseFile.path}',
        '--patch=${patchFile.path}',
        '--output=${artifactFile.path}',
        '--app-id=app.test',
        '--app-build-id=1.0.0+1',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--sdk-hash=sdk',
        '--target-os=ios',
        '--target-arch=arm64',
        '--runtime-mode=$runtimeModeNativeAot',
        '--full-snapshot=true',
      ]);
      await _runTool([
        'encrypt',
        '--input=${artifactFile.path}',
        '--output=${encryptedFile.path}',
        '--key-id=test-key',
        '--key-hex=$keyHex',
        '--nonce-hex=$nonceHex',
      ]);
      await _runToolExpectFailure([
        'verify',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--base=${baseFile.path}',
        '--require-ios-app-store-safe=true',
      ]);

      await _runToolExpectFailure([
        'link',
        '--base=${baseFile.path}',
        '--patch=${patchFile.path}',
        '--output=${artifactFile.path}',
        '--app-id=app.test',
        '--app-build-id=1.0.0+1',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--sdk-hash=sdk',
        '--target-os=ios',
        '--target-arch=arm64',
        '--runtime-mode=dart-dynamic-modules',
        '--full-snapshot=true',
      ]);

      await _runTool([
        'link',
        '--base=${baseFile.path}',
        '--patch=${patchFile.path}',
        '--output=${artifactFile.path}',
        '--app-id=app.test',
        '--app-build-id=1.0.0+1',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--sdk-hash=sdk',
        '--target-os=ios',
        '--target-arch=arm64',
        '--runtime-mode=$runtimeModeDartBytecodeInterpreter',
      ]);
      final interpreterArtifactJson = readJsonFile(artifactFile);
      expect(interpreterArtifactJson['payload_kind'], payloadKindFullSnapshot);
      await _runTool([
        'encrypt',
        '--input=${artifactFile.path}',
        '--output=${encryptedFile.path}',
        '--key-id=test-key',
        '--key-hex=$keyHex',
        '--nonce-hex=$nonceHex',
      ]);
      await _runTool([
        'verify',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--base=${baseFile.path}',
        '--require-ios-app-store-safe=true',
      ]);

      await _runTool([
        'link',
        '--base=${baseFile.path}',
        '--patch=${patchFile.path}',
        '--output=${artifactFile.path}',
        '--app-id=app.test',
        '--app-build-id=1.0.0+1',
        '--base-flavor-id=free',
        '--base-license-type=free',
        '--flavor-id=pro',
        '--license-type=pro',
        '--sdk-hash=sdk',
        '--target-os=windows',
        '--target-arch=x64',
        '--full-snapshot=true',
        '--offline-expires-at=2030-01-01T00:00:00Z',
      ]);
      await _runTool([
        'encrypt',
        '--input=${artifactFile.path}',
        '--output=${encryptedFile.path}',
        '--key-id=test-key',
        '--key-hex=$keyHex',
        '--nonce-hex=$nonceHex',
      ]);

      final dump = await _runTool([
        'dump-blobs',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--base=${baseFile.path}',
        '--output=${reconstructedFile.path}',
        '--now=2029-01-01T00:00:00Z',
      ]);
      final dumpJson = (jsonDecode(dump.stdout as String) as Map)
          .cast<String, Object?>();
      expect(
        dumpJson['artifact_sha256'],
        sha256Hex(encryptedFile.readAsBytesSync()),
      );
      expect(dumpJson['reconstructed_patch_sha256'], sha256Hex(patchBytes));
      expect(reconstructedFile.readAsBytesSync(), patchBytes);

      await _runToolExpectFailure([
        'dump-blobs',
        '--input=${encryptedFile.path}',
        '--key-hex=$keyHex',
        '--base=${baseFile.path}',
        '--output=${reconstructedFile.path}',
        '--now=2031-01-01T00:00:00Z',
      ]);
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  }, timeout: const Timeout.factor(3));
}

Future<ProcessResult> _invokeTool(List<String> args) {
  final packageDir = _packageDir();
  const variable = 'SHOREBIRD_TEST_AOT_TOOLS_EXECUTABLE';
  final executable = Platform.environment[variable];
  if (executable == null) {
    return Process.run(
      Platform.resolvedExecutable,
      ['bin/open_aot_patch_tools.dart', ...args],
      workingDirectory: packageDir.path,
    );
  }

  final file = File(executable);
  if (!file.isAbsolute) {
    fail('$variable must be an absolute path. Got "$executable".');
  }
  final stat = file.statSync();
  final canExecute = Platform.isWindows
      ? executable.toLowerCase().endsWith('.exe')
      : (stat.mode & 0x49) != 0;
  if (stat.type != FileSystemEntityType.file || !canExecute) {
    fail('$variable must point to an executable file. Got "$executable".');
  }
  return Process.run(executable, args, workingDirectory: packageDir.path);
}

Future<ProcessResult> _runTool(List<String> args) async {
  final result = await _invokeTool(args);
  if (result.exitCode != 0) {
    final output = [
      result.exitCode,
      'stdout:',
      result.stdout,
      'stderr:',
      result.stderr,
    ].join('\n');
    fail('open_aot_patch_tools ${args.join(' ')} failed with $output');
  }
  return result;
}

Future<ProcessResult> _runToolExpectFailure(List<String> args) async {
  final result = await _invokeTool(args);
  if (result.exitCode == 0) {
    fail('open_aot_patch_tools ${args.join(' ')} unexpectedly succeeded');
  }
  return result;
}

Directory _packageDir() {
  final direct = Directory.current;
  if (File('${direct.path}/bin/open_aot_patch_tools.dart').existsSync()) {
    return direct;
  }
  final workspaceMember = Directory(
    '${direct.path}/packages/open_aot_patch_tools',
  );
  final workspaceTool = File(
    '${workspaceMember.path}/bin/open_aot_patch_tools.dart',
  );
  if (workspaceTool.existsSync()) {
    return workspaceMember;
  }
  fail('Unable to locate open_aot_patch_tools package directory.');
}
