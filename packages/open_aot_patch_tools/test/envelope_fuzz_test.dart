import 'dart:convert';
import 'dart:math';

import 'package:open_aot_patch_tools/open_aot_patch_tools.dart';
import 'package:test/test.dart';

void main() {
  group('P5 envelope & metadata boundary fuzzing', () {
    final rng = Random(0x5B04EB1D);
    final key = List<int>.generate(32, (i) => (i * 17 + 5) & 0xff);
    final nonce = List<int>.generate(12, (i) => (i * 23 + 11) & 0xff);
    final baseSnapshot = List<int>.generate(128, (i) => i & 0xff);
    final patchSnapshot = List<int>.generate(160, (i) => (255 - i) & 0xff);
    final validProfileId = 'sha256:${List<String>.filled(32, 'a5').join()}';

    EncryptedPatchArtifact makeValidEnvelope({String? bytecodeProfileId}) {
      final metadata = PatchMetadata(
        appId: 'app.fuzz.test',
        appBuildId: '1.0.0+1',
        baseFlavorId: 'free',
        baseLicenseType: 'free',
        flavorId: 'pro',
        licenseType: 'pro',
        sdkHash: 'sdk-fuzz',
        baseSnapshotHash: sha256Hex(baseSnapshot),
        patchSnapshotHash: sha256Hex(patchSnapshot),
        targetOs: 'macos',
        targetArch: 'arm64',
        runtimeMode: runtimeModeDartBytecodeInterpreter,
        offlineExpiresAt: '2030-01-01T00:00:00.000Z',
        bytecodeProfileId: bytecodeProfileId,
      );
      final linked = linkArtifacts(
        baseSnapshot: baseSnapshot,
        patchSnapshot: patchSnapshot,
        metadata: metadata,
        forceFullSnapshot: true,
      );
      return encryptArtifact(
        artifact: linked,
        keyId: 'fuzz-key',
        key: key,
        nonce: nonce,
      );
    }

    test('random bit-flips and truncations across ciphertext, tag, and nonce always fail closed', () {
      final valid = makeValidEnvelope(bytecodeProfileId: validProfileId);
      final baseJson = valid.toJson();

      for (var iter = 0; iter < 300; ++iter) {
        final copy = jsonDecode(jsonEncode(baseJson)) as Map<String, Object?>;
        final enc = (copy['encryption']! as Map).cast<String, Object?>();
        final mode = iter % 5;

        if (mode == 0) {
          // Flip 1 random bit in ciphertext
          final ct = base64Decode(copy['encrypted_payload_base64']! as String);
          final pos = rng.nextInt(ct.length);
          ct[pos] ^= 1 << rng.nextInt(8);
          copy['encrypted_payload_base64'] = base64Encode(ct);
        } else if (mode == 1) {
          // Flip 1 random bit in auth tag
          final tag = base64Decode(enc['tag_base64']! as String);
          final pos = rng.nextInt(tag.length);
          tag[pos] ^= 1 << rng.nextInt(8);
          enc['tag_base64'] = base64Encode(tag);
        } else if (mode == 2) {
          // Flip 1 random bit in nonce
          final iv = base64Decode(enc['nonce_base64']! as String);
          final pos = rng.nextInt(iv.length);
          iv[pos] ^= 1 << rng.nextInt(8);
          enc['nonce_base64'] = base64Encode(iv);
        } else if (mode == 3) {
          // Truncate ciphertext
          final ct = base64Decode(copy['encrypted_payload_base64']! as String);
          final newLen = rng.nextInt(ct.length);
          copy['encrypted_payload_base64'] = base64Encode(ct.sublist(0, newLen));
        } else {
          // Mutate authenticated metadata field without re-encrypting
          final meta = (copy['metadata']! as Map).cast<String, Object?>();
          final field = iter % 3 == 0
              ? 'flavor_id'
              : (iter % 3 == 1 ? 'offline_expires_at' : 'bytecode_profile_id');
          if (field == 'bytecode_profile_id') {
            meta[field] = 'sha256:${List<String>.filled(32, '5a').join()}';
          } else if (field == 'offline_expires_at') {
            meta[field] = '2031-01-01T00:00:00.000Z';
          } else {
            meta[field] = 'enterprise';
          }
        }

        expect(
          () {
            final parsed = EncryptedPatchArtifact.fromJson(copy);
            parsed.decrypt(key);
          },
          throwsA(anyOf(isA<FormatException>(), isA<ArgumentError>())),
          reason: 'Mutation iter=$iter mode=$mode was unexpectedly accepted',
        );
      }
    });

    test('randomized malformed metadata and profile ids always fail closed without crashing', () {
      final validJson = makeValidEnvelope(bytecodeProfileId: validProfileId).metadata.toJson();
      const alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:-_/+. \t\n\x00';

      String randomString(int maxLen) {
        final len = rng.nextInt(maxLen + 1);
        return String.fromCharCodes(
          List<int>.generate(len, (_) => alphabet.codeUnitAt(rng.nextInt(alphabet.length))),
        );
      }

      for (var iter = 0; iter < 300; ++iter) {
        final m = Map<String, Object?>.from(validJson);
        final kind = iter % 4;
        if (kind == 0) {
          m['bytecode_profile_id'] = randomString(80);
        } else if (kind == 1) {
          m['offline_expires_at'] = randomString(40);
        } else if (kind == 2) {
          m['runtime_mode'] = randomString(32);
        } else {
          // Drop a required field
          final keys = m.keys.where((k) => k != 'bytecode_profile_id' && k != 'obfuscation_map_hash').toList();
          m.remove(keys[rng.nextInt(keys.length)]);
        }

        try {
          final parsed = PatchMetadata.fromJson(m);
          // If a random string happened to be valid, assert invariants hold.
          if (parsed.bytecodeProfileId != null) {
            expect(
              RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(parsed.bytecodeProfileId!),
              isTrue,
            );
          }
        } on FormatException {
          // Expected fail-closed rejection.
        } on ArgumentError {
          // Expected fail-closed rejection.
        }
      }
    });
  });
}
