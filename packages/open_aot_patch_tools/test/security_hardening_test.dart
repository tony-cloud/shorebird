import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart';
import 'package:test/test.dart';

void main() {
  const key = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, //
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31,
  ];
  const nonce = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
  final validProfileId = 'sha256:${'ab' * 32}';

  PatchMetadata makeMetadata({
    String? offlineExpiresAt = '2030-01-01T00:10:00.123456789Z',
    String runtimeMode = runtimeModeDartBytecodeInterpreter,
    String? bytecodeProfileId,
  }) => PatchMetadata(
    appId: 'app.security.test',
    appBuildId: '1.0.0+1',
    baseFlavorId: 'free',
    baseLicenseType: 'free',
    flavorId: 'pro',
    licenseType: 'pro',
    sdkHash: 'sdk-hash',
    baseSnapshotHash: sha256Hex(const [1, 2, 3]),
    patchSnapshotHash: sha256Hex(const [4, 5, 6, 7]),
    targetOs: 'ios',
    targetArch: 'arm64',
    runtimeMode: runtimeMode,
    offlineExpiresAt: offlineExpiresAt,
    bytecodeProfileId: bytecodeProfileId,
  );

  EncryptedPatchArtifact makeEncrypted({
    List<int> payload = const [4, 5, 6, 7],
    String? offlineExpiresAt = '2030-01-01T00:10:00.123456789Z',
    String? bytecodeProfileId,
    bool forceFullSnapshot = true,
  }) {
    final artifact = linkArtifacts(
      baseSnapshot: const [1, 2, 3],
      patchSnapshot: payload,
      metadata: makeMetadata(
        offlineExpiresAt: offlineExpiresAt,
        bytecodeProfileId: bytecodeProfileId,
      ),
      forceFullSnapshot: forceFullSnapshot,
    );
    return encryptArtifact(
      artifact: artifact,
      keyId: 'sec-key',
      key: key,
      nonce: nonce,
    );
  }

  group('patch_artifact security hardening', () {
    test(
      'rejects literal and unicode-escaped duplicate keys at all levels',
      () {
      final raw = canonicalJson(makeEncrypted().toJson());
      final duplicates = <String>[
        raw.replaceFirst('"format":', '"format":"x","format":'),
        raw.replaceFirst('"format":', r'"\u0066ormat":"x","format":'),
        raw.replaceFirst('"metadata":', r'"\u006detadata":{},"metadata":'),
        raw.replaceFirst(
          '"encryption":',
          r'"\u0065ncryption":{},"encryption":',
        ),
        raw.replaceFirst('"app_id":', '"app_id":"x","app_id":'),
        raw.replaceFirst('"app_id":', r'"\u0061pp_id":"x","app_id":'),
        raw.replaceFirst('"key_id":', '"key_id":"x","key_id":'),
        raw.replaceFirst('"key_id":', r'"\u006bey_id":"x","key_id":'),
        raw.replaceFirst(
          '"nonce_base64":',
          r'"\u006eonce_base64":"x","nonce_base64":',
        ),
      ];
      for (final candidate in duplicates) {
        expect(
          () => EncryptedPatchArtifact.fromBytes(utf8.encode(candidate)),
          throwsFormatException,
          reason: candidate,
        );
      }
    });

    test(
      'rejects control chars and unpaired surrogates in wire & map inputs',
      () {
      final base = makeEncrypted();
      final raw = canonicalJson(base.toJson());
      for (final bad in [
        r'\u0000',
        r'\u0001',
        r'\u001f',
        r'\u007f',
        r'\b',
        r'\f',
        r'\r',
        r'\t',
        r'\n',
        r'\ud800',
        r'\udc00',
        r'\ud83d\ud83d',
        r'\ude00\ud83d',
        r'\ud800x',
        '\x00',
        '\x1f',
        '\x7f',
      ]) {
        expect(
          () => EncryptedPatchArtifact.fromBytes(
            utf8.encode(raw.replaceFirst('sec-key', bad)),
          ),
          throwsFormatException,
          reason: 'wire bad=$bad',
        );
      }

      // Direct PatchMetadata.fromJson and PatchArtifact.fromJson also reject
      // control chars, unpaired surrogates, and non-string optional fields.
      for (final badStr in ['a\x00b', 'a\x1fb', 'a\x7fb', '\ud800', '\udc00']) {
        final meta = makeMetadata().toJson()..['app_id'] = badStr;
        expect(() => PatchMetadata.fromJson(meta), throwsFormatException);
        final optMeta = makeMetadata().toJson()..['base_flavor_id'] = badStr;
        expect(() => PatchMetadata.fromJson(optMeta), throwsFormatException);
      }
      for (final field in [
        'base_flavor_id',
        'base_license_type',
        'runtime_mode',
        'obfuscation_map_hash',
      ]) {
        final meta = makeMetadata().toJson()..[field] = 123;
        expect(
          () => PatchMetadata.fromJson(meta),
          throwsFormatException,
          reason: 'non-string $field',
        );
      }
    });

    test('rejects reconstructed_size overflow and malformed numeric forms', () {
      final raw = canonicalJson(makeEncrypted().toJson());
      for (final badSize in [
        '-1',
        '-0',
        '00',
        '04',
        '4.0',
        '4.5',
        '1e2',
        '9223372036854775808', // 2^63 (int64 overflow)
        '18446744073709551615', // 2^64 - 1 (20 digits)
        '99999999999999999999',
        '"4"',
        'null',
      ]) {
        final mutated = raw.replaceFirst(
          '"reconstructed_size":4',
          '"reconstructed_size":$badSize',
        );
        expect(
          () => EncryptedPatchArtifact.fromBytes(utf8.encode(mutated)),
          throwsFormatException,
          reason: 'wire reconstructed_size=$badSize',
        );
      }

      // PatchArtifact.fromJson must not saturate overflowing JSON doubles or
      // silently truncate floats / accept negative sizes.
      final plain = linkArtifacts(
        baseSnapshot: const [1, 2, 3],
        patchSnapshot: const [4, 5, 6, 7],
        metadata: makeMetadata(offlineExpiresAt: '2030-01-01T00:00:00Z'),
        forceFullSnapshot: true,
      );
      final plainRaw = jsonEncode(plain.toJson());
      for (final badJsonNumber in [
        '18446744073709551615',
        '9223372036854775808',
        '1e30',
        '4.5',
        '-1',
        '"4"',
        'null',
      ]) {
        final decoded =
            jsonDecode(
                  plainRaw.replaceFirst(
                    '"reconstructed_size":4',
                    '"reconstructed_size":$badJsonNumber',
                  ),
                )
                as Map<String, Object?>;
        expect(
          () => PatchArtifact.fromJson(decoded),
          throwsFormatException,
          reason: 'plain reconstructed_size=$badJsonNumber',
        );
      }
      final nanMap = plain.toJson()..['reconstructed_size'] = double.nan;
      expect(() => PatchArtifact.fromJson(nanMap), throwsFormatException);
      final infMap = plain.toJson()..['reconstructed_size'] = double.infinity;
      expect(() => PatchArtifact.fromJson(infMap), throwsFormatException);
    });

    test('rejects non-canonical base64 in nonce, tag, ciphertext, payload', () {
      // Choose payload, nonce, and tag containing '+' or '/' in standard base64
      // so we can test URL-safe substitution as well as padding bit mutations.
      final trickyKey = List<int>.generate(32, (i) => (i * 37 + 13) & 0xff);
      final trickyNonce = [0xfb, 0xff, 0xfe, 3, 4, 5, 6, 7, 8, 9, 10, 11];
      final artifact = linkArtifacts(
        baseSnapshot: const [1, 2, 3],
        patchSnapshot: List<int>.generate(20, (i) => (i * 53 + 7) & 0xff),
        metadata: makeMetadata(bytecodeProfileId: validProfileId),
        forceFullSnapshot: true,
      );
      final encrypted = encryptArtifact(
        artifact: artifact,
        keyId: 'b64-key',
        key: trickyKey,
        nonce: trickyNonce,
      );
      final baseJson = encrypted.toJson();
      final enc = (baseJson['encryption']! as Map).cast<String, Object?>();
      final nonceB64 = enc['nonce_base64']! as String;
      final tagB64 = enc['tag_base64']! as String;
      final ctB64 = baseJson['encrypted_payload_base64']! as String;
      expect(nonceB64, anyOf(contains('+'), contains('/')));

      // URL-safe substitution on nonce_base64 must fail.
      final urlNonceJson =
          jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
      (urlNonceJson['encryption']! as Map)['nonce_base64'] = nonceB64
          .replaceAll('+', '-')
          .replaceAll('/', '_');
      expect(
        () => EncryptedPatchArtifact.fromJson(urlNonceJson),
        throwsFormatException,
      );

      // Missing padding on tag_base64 must fail.
      final unpaddedTagJson =
          jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
      (unpaddedTagJson['encryption']! as Map)['tag_base64'] = tagB64.replaceAll(
        '=',
        '',
      );
      expect(
        () => EncryptedPatchArtifact.fromJson(unpaddedTagJson),
        throwsFormatException,
      );

      // Non-zero trailing padding bits on tag_base64 (16 bytes -> 22 chars + ==
      // -> 4 unused trailing bits; valid 22nd char is always A/Q/g/w, so adding
      // 1 to its code unit sets an unused padding bit to 1) must fail.
      final badPadChar = String.fromCharCode(tagB64.codeUnitAt(21) + 1);
      final malleableTag = '${tagB64.substring(0, 21)}$badPadChar==';
      final malleableTagJson =
          jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
      (malleableTagJson['encryption']! as Map)['tag_base64'] = malleableTag;
      expect(
        () => EncryptedPatchArtifact.fromJson(malleableTagJson),
        throwsFormatException,
      );

      // URL-safe substitution on encrypted_payload_base64 must fail.
      final urlCt = ctB64.replaceAll('+', '-').replaceAll('/', '_');
      if (urlCt != ctB64) {
        final urlCtJson =
            jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
        urlCtJson['encrypted_payload_base64'] = urlCt;
        expect(
          () => EncryptedPatchArtifact.fromJson(urlCtJson),
          throwsFormatException,
        );
      }

      // Wrong nonce / tag decoded lengths must fail.
      for (final badNonce in [
        base64Encode(List<int>.filled(11, 1)),
        base64Encode(List<int>.filled(13, 1)),
      ]) {
        final j = jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
        (j['encryption']! as Map)['nonce_base64'] = badNonce;
        expect(() => EncryptedPatchArtifact.fromJson(j), throwsFormatException);
      }
      for (final badTag in [
        base64Encode(List<int>.filled(15, 1)),
        base64Encode(List<int>.filled(17, 1)),
      ]) {
        final j = jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
        (j['encryption']! as Map)['tag_base64'] = badTag;
        expect(() => EncryptedPatchArtifact.fromJson(j), throwsFormatException);
      }

      // Non-canonical base64 in plain PatchArtifact.fromJson must fail.
      final plainWithSlash = linkArtifacts(
        baseSnapshot: const [],
        patchSnapshot: const [0xfb, 0xff, 0xfe, 1],
        metadata: makeMetadata(offlineExpiresAt: '2030-01-01T00:00:00Z'),
        forceFullSnapshot: true,
      ).toJson();
      final rawPlainB64 = plainWithSlash['payload_base64']! as String;
      plainWithSlash['payload_base64'] = rawPlainB64
          .replaceAll('+', '-')
          .replaceAll('/', '_');
      expect(
        () => PatchArtifact.fromJson(plainWithSlash),
        throwsFormatException,
      );
    });

    test('validates strict UTC calendar & fractional timestamp edge cases', () {
      // Truncation toward earlier microsecond (never round up .999999999Z).
      final nineNines = makeMetadata(
        offlineExpiresAt: '2030-01-01T23:59:59.999999999Z',
      );
      expect(
        nineNines.offlineExpiresAtDateTime,
        DateTime.utc(2030, 1, 1, 23, 59, 59, 999, 999),
      );
      expect(
        nineNines.isOfflineExpired(
          now: DateTime.utc(2030, 1, 1, 23, 59, 59, 999, 998),
        ),
        isFalse,
      );
      expect(
        nineNines.isOfflineExpired(
          now: DateTime.utc(2030, 1, 1, 23, 59, 59, 999, 999),
        ),
        isTrue,
      );

      // PatchMetadata.fromJson must reject invalid calendar dates and non-UTC
      // formats instead of silently normalizing rollovers.
      for (final badTimestamp in [
        '2030-02-29T00:00:00Z',
        '2030-02-30T00:00:00Z',
        '2030-01-01T24:00:00Z',
        '2030-01-01T00:00:60Z',
        '2030-00-01T00:00:00Z',
        '2030-01-00T00:00:00Z',
        '1969-12-31T23:59:59.999999999Z',
        '2030-01-01 00:00:00',
        '2030-01-01T00:00:00+02:00',
        '2030-01-01T00:00:00+00:00',
        '2030-01-01t00:00:00z',
        '2030-01-01T00:00:00.1234567890Z',
        '2030-01-01T00:00:00.Z',
      ]) {
        final meta = makeMetadata().toJson()
          ..['offline_expires_at'] = badTimestamp;
        expect(
          () => PatchMetadata.fromJson(meta),
          throwsFormatException,
          reason: badTimestamp,
        );
      }
    });

    test('validates bytecode_profile_id strictly in wire envelopes', () {
      final raw = canonicalJson(
        makeEncrypted(bytecodeProfileId: validProfileId).toJson(),
      );
      for (final badProfile in [
        'sha256:${'AB' * 32}',
        'sha256:${'ab' * 31}',
        'sha256:${'ab' * 32}a',
        'sha512:${'ab' * 32}',
        'ab' * 32,
        '',
      ]) {
        expect(
          () => EncryptedPatchArtifact.fromBytes(
            utf8.encode(raw.replaceFirst(validProfileId, badProfile)),
          ),
          throwsFormatException,
          reason: badProfile,
        );
      }
    });

    test('enforces key, nonce, tag, hex, and payload_kind invariants', () {
      final encrypted = makeEncrypted();
      expect(() => encrypted.decrypt(key.sublist(0, 16)), throwsArgumentError);
      expect(() => encrypted.decrypt(key.sublist(0, 24)), throwsArgumentError);
      expect(
        () => encrypted.decrypt([...key.sublist(0, 31), 256]),
        throwsArgumentError,
      );
      expect(
        () => encrypted.decrypt([...key.sublist(0, 31), -1]),
        throwsArgumentError,
      );

      // Direct-constructed short tag or bad nonce length must fail in decrypt.
      final shortTag = EncryptedPatchArtifact(
        metadata: encrypted.metadata,
        encryptedPayload: encrypted.encryptedPayload,
        payloadKind: encrypted.payloadKind,
        reconstructedSize: encrypted.reconstructedSize,
        keyId: encrypted.keyId,
        nonce: encrypted.nonce,
        tag: encrypted.tag.sublist(0, 8),
        aadSha256: encrypted.aadSha256,
        payloadSha256: encrypted.payloadSha256,
      );
      expect(() => shortTag.decrypt(key), throwsFormatException);

      // readHexBytes rejects signed/whitespace hex pairs.
      expect(() => readKey('-1' * 32), throwsArgumentError);
      expect(() => readKey('+1' * 32), throwsArgumentError);
      expect(() => readKey(' 1' * 32), throwsArgumentError);
      expect(() => readNonce('-a' * 12), throwsArgumentError);

      // Unknown payload_kind rejected on parse.
      final badKindJson =
          jsonDecode(jsonEncode(encrypted.toJson())) as Map<String, Object?>;
      badKindJson['payload_kind'] = 'malicious-kind';
      expect(
        () => EncryptedPatchArtifact.fromJson(badKindJson),
        throwsFormatException,
      );
    });

    test('canonicalJson sorts non-ASCII keys by Unicode code point order', () {
      final encoded = canonicalJson({'\u{10000}': 2, '\ue000': 1});
      expect(encoded, '{"\ue000":1,"\u{10000}":2}');
    });

    test(
      'reconstructPatchSnapshot enforces size checks & prevents diff overflow',
      () {
      // Full snapshot tampered reconstructed_size must fail.
      expect(
        () => reconstructPatchSnapshot(
          baseSnapshot: const [1, 2, 3],
          payload: const [4, 5, 6, 7],
          payloadKind: payloadKindFullSnapshot,
          reconstructedSize: 99,
        ),
        throwsFormatException,
      );

      // Empty payload with non-empty bytes or wrong reconstructedSize fails.
      expect(
        () => reconstructPatchSnapshot(
          baseSnapshot: const [1, 2, 3],
          payload: const [1],
          payloadKind: payloadKindEmpty,
          reconstructedSize: 3,
        ),
        throwsFormatException,
      );
      expect(
        () => reconstructPatchSnapshot(
          baseSnapshot: const [1, 2, 3],
          payload: const [],
          payloadKind: payloadKindEmpty,
          reconstructedSize: 99,
        ),
        throwsFormatException,
      );

      // Binary diff with signed 64-bit chunkOffset + chunkLength overflow
      // (chunkOffset = 0x7fffffffffffffff, chunkLength = 1) must throw
      // FormatException rather than bypassing bounds and throwing RangeError.
      final overflowDiff = BytesBuilder()
        ..add([0x4f, 0x41, 0x50, 0x44, 0x31]) // OAPD1
        ..add(_u64(16)) // targetSize = 16
        ..add(_u32(1)) // chunkCount = 1
        ..add(_u64(0x7fffffffffffffff)) // chunkOffset = int64 max
        ..add(_u32(1)) // chunkLength = 1
        ..add([0x42]);
      expect(
        () => reconstructPatchSnapshot(
          baseSnapshot: List<int>.filled(16, 0),
          payload: overflowDiff.takeBytes(),
          payloadKind: payloadKindBinaryDiff,
          reconstructedSize: 16,
        ),
        throwsFormatException,
      );

      // Binary diff with negative reconstructedSize or huge targetSize must
      // fail closed with FormatException before allocating.
      final hugeTargetDiff = BytesBuilder()
        ..add([0x4f, 0x41, 0x50, 0x44, 0x31])
        ..add(_u64(600 * 1024 * 1024))
        ..add(_u32(0));
      expect(
        () => reconstructPatchSnapshot(
          baseSnapshot: const [],
          payload: hugeTargetDiff.takeBytes(),
          payloadKind: payloadKindBinaryDiff,
          reconstructedSize: 600 * 1024 * 1024,
        ),
        throwsFormatException,
      );
      expect(
        () => reconstructPatchSnapshot(
          baseSnapshot: const [],
          payload:
              (BytesBuilder()
                    ..add([0x4f, 0x41, 0x50, 0x44, 0x31])
                    ..add(_u64(-1))
                    ..add(_u32(0)))
                  .takeBytes(),
          payloadKind: payloadKindBinaryDiff,
          reconstructedSize: -1,
        ),
        throwsFormatException,
      );
    });
  });

  group('FullReplacementBundle profile binding & boundary hardening', () {
    const root = 'package:app/main.dart';
    const other = 'package:app/other.dart';
    final digestA = List<int>.generate(32, (i) => 0x10 + i);
    final digestB = List<int>.generate(32, (i) => 0x40 + i);
    final host = List<int>.generate(32, (i) => i);

    List<int> dbp3(List<int> digest, List<int> body) => [
      0x33, 0x50, 0x42, 0x44, // DBP3
      3, 0, 0, 0, // version 3 LE
      ...digest,
      ...body,
    ];

    const dbc3Base = [0x33, 0x43, 0x42, 0x44, 1, 2, 3];
    const dbc3Update = [0x33, 0x43, 0x42, 0x44, 4, 5, 6];

    FullReplacementBundle makeBundle({
      required List<int> baseComp,
      required List<int> comp,
      required List<String> currentUris,
      required List<String> removedUris,
      List<int>? profileDigest,
    }) => FullReplacementBundle(
      manifest: FullReplacementManifest(
        hostAbi: host,
        baselineDigest: sha256.convert(baseComp).bytes,
        currentDigest: sha256.convert(comp).bytes,
        rootUri: root,
        baselineUris: const [root],
        currentUris: currentUris,
        removedUris: removedUris,
      ),
      component: comp,
      bytecodeProfileDigest: profileDigest,
    );

    test('validateUpdateAgainst enforces identical bytecodeProfileDigest', () {
      final baseProfileA = dbp3(digestA, const [1, 2, 3]);
      final updateProfileA = dbp3(digestA, const [4, 5, 6]);
      final updateProfileB = dbp3(digestB, const [4, 5, 6]);

      final releasedA = makeBundle(
        baseComp: baseProfileA,
        comp: baseProfileA,
        currentUris: const [root],
        removedUris: const [],
        profileDigest: digestA,
      );
      final validUpdateA = makeBundle(
        baseComp: baseProfileA,
        comp: updateProfileA,
        currentUris: const [root, other],
        removedUris: const [],
        profileDigest: digestA,
      )..validateUpdateAgainst(releasedA);
      expect(validUpdateA.bytecodeProfileDigest, digestA);

      // Update with profile B against baseline with profile A must fail.
      final mismatchedUpdateB = makeBundle(
        baseComp: baseProfileA,
        comp: updateProfileB,
        currentUris: const [root, other],
        removedUris: const [],
        profileDigest: digestB,
      );
      expect(
        () => mismatchedUpdateB.validateUpdateAgainst(releasedA),
        throwsFormatException,
      );

      // Canonical DBC3 update against diversified DBP3 baseline must fail.
      final canonicalUpdateAgainstA = makeBundle(
        baseComp: baseProfileA,
        comp: dbc3Update,
        currentUris: const [root, other],
        removedUris: const [],
      );
      expect(
        () => canonicalUpdateAgainstA.validateUpdateAgainst(releasedA),
        throwsFormatException,
      );

      // Diversified DBP3 update against canonical DBC3 baseline must fail.
      final releasedCanonical = makeBundle(
        baseComp: dbc3Base,
        comp: dbc3Base,
        currentUris: const [root],
        removedUris: const [],
      );
      final diversifiedAgainstCanonical = makeBundle(
        baseComp: dbc3Base,
        comp: updateProfileA,
        currentUris: const [root, other],
        removedUris: const [],
        profileDigest: digestA,
      );
      expect(
        () => diversifiedAgainstCanonical.validateUpdateAgainst(
          releasedCanonical,
        ),
        throwsFormatException,
      );
    });

    test('rejects big-endian DBP3 version and 0xffffffff length overflows', () {
      final valid = makeBundle(
        baseComp: dbp3(digestA, const [1]),
        comp: dbp3(digestA, const [1]),
        currentUris: const [root],
        removedUris: const [],
        profileDigest: digestA,
      ).encode();

      // Overflowing manifestLength and componentLength (0xffffffff).
      for (final offset in [12, 16, 20]) {
        final mutated = Uint8List.fromList(valid);
        ByteData.sublistView(mutated).setUint32(
          offset,
          0xffffffff,
          Endian.little,
        );
        expect(
          () => FullReplacementBundle.decode(
            mutated,
            bytecodeProfileDigest: digestA,
          ),
          throwsFormatException,
          reason: 'u32 overflow at header offset $offset',
        );
      }

      // Big-endian DBP3 version (0x03000000 instead of 3 LE) must fail.
      final bigEndianVersion = [
        0x33, 0x50, 0x42, 0x44, // DBP3
        0, 0, 0, 3, // wrong endian version
        ...digestA,
        1,
      ];
      expect(
        () => makeBundle(
          baseComp: bigEndianVersion,
          comp: bigEndianVersion,
          currentUris: const [root],
          removedUris: const [],
          profileDigest: digestA,
        ),
        throwsFormatException,
      );
    });
  });

  group('VmcodeHeader integer overflow hardening', () {
    test('rejects negative/wrapping u64 elfSize that cancels elfOffset', () {
      // Buffer is 16384 bytes; header sets elfOffset = 32768 (> buffer!) and
      // elfSize = -16384 (0xffffffffffffc000), so elfOffset + elfSize == 16384!
      final buf = Uint8List(VmcodeHeader.elfAlignment)
        ..setRange(0, VmcodeHeader.magic.length, VmcodeHeader.magic);
      final d = ByteData.sublistView(buf)
        ..setUint32(8, VmcodeHeader.version, Endian.little)
        ..setUint32(12, 32768, Endian.little)
        ..setUint64(16, 32768, Endian.little)
        ..setUint64(24, -16384, Endian.little)
        ..setUint32(32, 0, Endian.little)
        ..setUint32(36, VmcodeHeader.linkEntryBytes, Endian.little)
        ..setUint32(40, VmcodeHeader.fixedBytes, Endian.little)
        ..setUint32(44, 0, Endian.little);
      expect(d.getInt64(24, Endian.little), -16384);
      expect(() => VmcodeHeader.parse(buf), throwsFormatException);
    });
  });
}

Uint8List _u32(int value) =>
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List();

Uint8List _u64(int value) =>
    (ByteData(8)..setUint64(0, value, Endian.little)).buffer.asUint8List();
