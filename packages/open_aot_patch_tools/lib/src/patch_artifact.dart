import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

/// JSON format marker for an unencrypted compact AOT patch artifact.
const artifactFormat = 'open-aot-vmcode-v1';

/// JSON format marker for an AES-GCM encrypted compact AOT patch artifact.
const encryptedArtifactFormat = 'open-aot-vmcode-encrypted-v1';

/// Payload kind used when the patch snapshot is identical to the base.
const payloadKindEmpty = 'empty';

/// Payload kind used when the artifact stores the full patch snapshot.
const payloadKindFullSnapshot = 'full-snapshot';

/// Payload kind used when the artifact stores an open binary diff.
const payloadKindBinaryDiff = 'binary-diff-v1';

/// Runtime mode used by today's open patch loader. The payload contains native
/// AOT snapshot instructions and therefore needs executable mapping at runtime.
const runtimeModeNativeAot = 'native-aot';

/// Runtime mode for App Store-safe iOS payloads interpreted by Dart VM code
/// already present in the app. The current open runtime requires these
/// artifacts to carry a directly loadable full bytecode snapshot.
const runtimeModeDartBytecodeInterpreter = 'dart-bytecode-interpreter';

/// Runtime modes understood by this artifact format.
const knownRuntimeModes = {
  runtimeModeNativeAot,
  runtimeModeDartBytecodeInterpreter,
};

/// Compatibility metadata bound to a compact AOT patch artifact.
class PatchMetadata {
  /// Creates patch metadata for one application build and flavor.
  const PatchMetadata({
    required this.appId,
    required this.appBuildId,
    required this.flavorId,
    required this.licenseType,
    required this.sdkHash,
    required this.baseSnapshotHash,
    required this.patchSnapshotHash,
    required this.targetOs,
    required this.targetArch,
    this.runtimeMode = runtimeModeNativeAot,
    this.baseFlavorId,
    this.baseLicenseType,
    this.obfuscationMapHash,
    this.offlineExpiresAt,
    this.bytecodeProfileId,
  });

  /// Reads metadata from the JSON representation used by patch artifacts.
  factory PatchMetadata.fromJson(Map<String, Object?> json) =>
      PatchMetadata._read(
        json,
        _optionalIso8601UtcString(json, 'offline_expires_at'),
      );

  factory PatchMetadata._read(
    Map<String, Object?> json,
    String? offlineExpiresAt,
  ) => PatchMetadata(
    appId: _string(json, 'app_id'),
    appBuildId: _string(json, 'app_build_id'),
    baseFlavorId: _optionalString(json, 'base_flavor_id'),
    baseLicenseType: _optionalString(json, 'base_license_type'),
    flavorId: _string(json, 'flavor_id'),
    licenseType: _string(json, 'license_type'),
    sdkHash: _string(json, 'sdk_hash'),
    baseSnapshotHash: _string(json, 'base_snapshot_hash'),
    patchSnapshotHash: _string(json, 'patch_snapshot_hash'),
    targetOs: _string(json, 'target_os'),
    targetArch: _string(json, 'target_arch'),
    runtimeMode: _optionalString(json, 'runtime_mode') ?? runtimeModeNativeAot,
    obfuscationMapHash: _optionalString(json, 'obfuscation_map_hash'),
    offlineExpiresAt: offlineExpiresAt,
    bytecodeProfileId: _optionalBytecodeProfileId(json),
  );

  /// Stable application identifier.
  final String appId;

  /// Application build identifier that produced the base snapshot.
  final String appBuildId;

  /// Optional source flavor this patch is allowed to replace.
  final String? baseFlavorId;

  /// Optional source license type this patch is allowed to replace.
  final String? baseLicenseType;

  /// Target flavor after the patch is applied.
  final String flavorId;

  /// Target license type after the patch is applied.
  final String licenseType;

  /// Hash identifying the Dart/Flutter SDK build.
  final String sdkHash;

  /// SHA-256 hash of the base snapshot bytes.
  final String baseSnapshotHash;

  /// SHA-256 hash of the reconstructed patch snapshot bytes.
  final String patchSnapshotHash;

  /// Target operating system, for example `windows` or `ios`.
  final String targetOs;

  /// Target CPU architecture, for example `x64` or `arm64`.
  final String targetArch;

  /// Runtime execution mode required by this patch payload.
  ///
  /// Existing artifacts without this field are treated as
  /// [runtimeModeNativeAot] for backward compatibility.
  final String runtimeMode;

  /// Optional hash of the obfuscation map used by base and patch builds.
  final String? obfuscationMapHash;

  /// Optional UTC timestamp after which an installed offline patch must be
  /// removed if no newer patch is available.
  final String? offlineExpiresAt;

  /// The `sha256:` ID of the diversification profile the payload's bytecode
  /// is encoded with (contract v3, docs/HARDENING_CONTRACTS.md §11.4), or null
  /// for canonical bytecode. Serialized as `bytecode_profile_id` only when
  /// set, so canonical envelopes and their AAD are unchanged.
  final String? bytecodeProfileId;

  /// Parsed [offlineExpiresAt], or null when this patch has no offline limit.
  DateTime? get offlineExpiresAtDateTime => offlineExpiresAt == null
      ? null
      : DateTime.parse(offlineExpiresAt!).toUtc();

  /// Returns true when the offline validity window has expired.
  bool isOfflineExpired({DateTime? now}) {
    final expiresAt = offlineExpiresAtDateTime;
    if (expiresAt == null) return false;
    final checkedAt = (now ?? DateTime.now().toUtc()).toUtc();
    return !checkedAt.isBefore(expiresAt);
  }

  /// Whether this payload requires mapping newly supplied native instructions
  /// as executable memory at runtime.
  bool get requiresRuntimeExecutableMapping {
    _checkKnownRuntimeMode(runtimeMode);
    return runtimeMode == runtimeModeNativeAot;
  }

  /// Whether this artifact is safe to install in an iOS App Store build under
  /// the current open runtime model.
  ///
  /// The current native-AOT iOS loader is useful for development and local
  /// device testing, but it is not App Store-safe because it executes newly
  /// supplied native snapshot text from the app data container.
  bool get isIosAppStoreSafe {
    _checkKnownRuntimeMode(runtimeMode);
    return targetOs != 'ios' || !requiresRuntimeExecutableMapping;
  }

  /// Converts this metadata to the stable JSON map used as AES-GCM AAD.
  Map<String, Object?> toJson() => {
    'app_id': appId,
    'app_build_id': appBuildId,
    if (baseFlavorId != null) 'base_flavor_id': baseFlavorId,
    if (baseLicenseType != null) 'base_license_type': baseLicenseType,
    'flavor_id': flavorId,
    'license_type': licenseType,
    'sdk_hash': sdkHash,
    'base_snapshot_hash': baseSnapshotHash,
    'patch_snapshot_hash': patchSnapshotHash,
    'target_os': targetOs,
    'target_arch': targetArch,
    'runtime_mode': runtimeMode,
    if (obfuscationMapHash != null) 'obfuscation_map_hash': obfuscationMapHash,
    if (offlineExpiresAt != null) 'offline_expires_at': offlineExpiresAt,
    if (bytecodeProfileId != null) 'bytecode_profile_id': bytecodeProfileId,
  };
}

/// Unencrypted compact patch artifact.
class PatchArtifact {
  /// Creates an unencrypted compact patch artifact.
  const PatchArtifact({
    required this.metadata,
    required this.payload,
    required this.payloadKind,
    required this.reconstructedSize,
  });

  /// Reads and validates an unencrypted patch artifact JSON map.
  factory PatchArtifact.fromJson(Map<String, Object?> json) {
    final format = json['format'];
    if (format != artifactFormat) {
      throw FormatException('Unsupported artifact format: $format');
    }
    final payloadKind =
        _optionalString(json, 'payload_kind') ?? payloadKindFullSnapshot;
    if (!_knownPayloadKinds.contains(payloadKind)) {
      throw FormatException('Unsupported payload kind: $payloadKind');
    }
    final payloadBase64 = json['payload_base64'];
    if (payloadBase64 is! String ||
        (payloadBase64.isEmpty && payloadKind != payloadKindEmpty)) {
      throw const FormatException(
        'Expected non-empty string field "payload_base64".',
      );
    }
    final payload = _decodeCanonicalBase64(payloadBase64, 'payload_base64');
    final payloadHash = _optionalString(json, 'payload_sha256');
    if (payloadHash != null && payloadHash != sha256Hex(payload)) {
      throw const FormatException('Patch payload hash mismatch.');
    }
    final rawSize = json['reconstructed_size'];
    if (json.containsKey('reconstructed_size') &&
        (rawSize is! int || rawSize < 0)) {
      throw const FormatException('Invalid reconstructed size.');
    }
    return PatchArtifact(
      metadata: PatchMetadata.fromJson(_envelopeObject(json, 'metadata')),
      payload: payload,
      payloadKind: payloadKind,
      reconstructedSize: rawSize as int?,
    );
  }

  /// Metadata used to validate app, SDK, flavor, and snapshot compatibility.
  final PatchMetadata metadata;

  /// Compact payload bytes, whose interpretation depends on [payloadKind].
  final List<int> payload;

  /// One of the `payloadKind*` constants.
  final String payloadKind;

  /// Expected byte length of the reconstructed patch snapshot.
  final int? reconstructedSize;

  /// Converts this artifact to its JSON representation.
  Map<String, Object?> toJson() => {
    'format': artifactFormat,
    'metadata': metadata.toJson(),
    'payload_kind': payloadKind,
    if (reconstructedSize != null) 'reconstructed_size': reconstructedSize,
    'payload_sha256': sha256Hex(payload),
    'payload_base64': base64Encode(payload),
  };

  /// Reconstructs the final patch snapshot from [baseSnapshot].
  List<int> reconstruct(List<int> baseSnapshot) => reconstructPatchSnapshot(
    baseSnapshot: baseSnapshot,
    payload: payload,
    payloadKind: payloadKind,
    reconstructedSize: reconstructedSize,
  );
}

/// AES-256-GCM encrypted compact patch artifact.
class EncryptedPatchArtifact {
  /// Creates an encrypted compact patch artifact.
  const EncryptedPatchArtifact({
    required this.metadata,
    required this.encryptedPayload,
    required this.payloadKind,
    required this.reconstructedSize,
    required this.keyId,
    required this.nonce,
    required this.tag,
    required this.aadSha256,
    required this.payloadSha256,
  }) : _hasRuntimeMode = true;

  /// Reads an encrypted envelope from its original UTF-8 JSON bytes.
  ///
  /// Hash the input bytes directly when verifying the artifact identity.
  factory EncryptedPatchArtifact.fromBytes(List<int> bytes) =>
      EncryptedPatchArtifact.fromJson(readPatchArtifactJson(bytes));

  /// Reads an encrypted artifact JSON map.
  ///
  /// Use [EncryptedPatchArtifact.fromBytes] to detect duplicate names in wire
  /// input.
  factory EncryptedPatchArtifact.fromJson(Map<String, Object?> json) {
    _validateEnvelopeFields(json, _encryptedRootFields);
    if (json['format'] != encryptedArtifactFormat) {
      throw const FormatException('Unsupported encrypted artifact format.');
    }
    final encryption = _envelopeObject(json, 'encryption');
    _validateEnvelopeFields(encryption, _encryptionFields);
    if (encryption['algorithm'] != 'AES-256-GCM') {
      throw const FormatException('Unsupported encryption algorithm.');
    }
    final metadata = _envelopeObject(json, 'metadata');
    _validateEnvelopeFields(metadata, _metadataFields);
    final expiry = metadata['offline_expires_at'] as String?;
    if (expiry != null) _validateEncryptedExpiry(expiry);
    final payloadKind =
        json['payload_kind'] as String? ?? payloadKindFullSnapshot;
    if (!_knownPayloadKinds.contains(payloadKind)) {
      throw FormatException('Unsupported payload kind: $payloadKind');
    }
    return EncryptedPatchArtifact._read(
      json,
      metadata,
      encryption,
      expiry,
      payloadKind,
    );
  }

  EncryptedPatchArtifact._read(
    Map<String, Object?> json,
    Map<String, Object?> fields,
    Map<String, Object?> encryption,
    String? expiry,
    this.payloadKind,
  ) : metadata = PatchMetadata._read(fields, expiry),
      _hasRuntimeMode = fields.containsKey('runtime_mode'),
      encryptedPayload = _decodeCanonicalBase64(
        json['encrypted_payload_base64'] as String? ??
            (throw const FormatException('Encrypted payload is missing.')),
        'encrypted_payload_base64',
      ),
      reconstructedSize = json['reconstructed_size'] as int?,
      keyId = _string(encryption, 'key_id'),
      nonce = _decodeFixedBase64(encryption, 'nonce_base64', 12),
      tag = _decodeFixedBase64(encryption, 'tag_base64', 16),
      aadSha256 = _string(encryption, 'aad_sha256'),
      payloadSha256 = _string(json, 'payload_sha256');

  final bool _hasRuntimeMode;

  Map<String, Object?> _metadataJson() {
    final json = metadata.toJson();
    if (!_hasRuntimeMode) json.remove('runtime_mode');
    return json;
  }

  /// Metadata used to validate app, SDK, flavor, and snapshot compatibility.
  final PatchMetadata metadata;

  /// AES-GCM ciphertext bytes without the authentication tag.
  final List<int> encryptedPayload;

  /// One of the `payloadKind*` constants.
  final String payloadKind;

  /// Expected byte length of the reconstructed patch snapshot.
  final int? reconstructedSize;

  /// Key identifier supplied to the app-owned key callback.
  final String keyId;

  /// AES-GCM nonce bytes.
  final List<int> nonce;

  /// AES-GCM authentication tag bytes.
  final List<int> tag;

  /// SHA-256 hash of the canonical metadata AAD.
  final String aadSha256;

  /// SHA-256 hash of the decrypted compact payload bytes.
  final String payloadSha256;

  /// Converts this encrypted artifact to its JSON representation.
  Map<String, Object?> toJson() => {
    'format': encryptedArtifactFormat,
    'metadata': _metadataJson(),
    'payload_kind': payloadKind,
    if (reconstructedSize != null) 'reconstructed_size': reconstructedSize,
    'payload_sha256': payloadSha256,
    'encrypted_payload_base64': base64Encode(encryptedPayload),
    'encryption': {
      'algorithm': 'AES-256-GCM',
      'key_id': keyId,
      'nonce_base64': base64Encode(nonce),
      'tag_base64': base64Encode(tag),
      'aad_sha256': aadSha256,
    },
  };

  /// Decrypts and authenticates the compact payload with [key].
  PatchArtifact decrypt(List<int> key) {
    _validateKeyBytes(
      key,
      expectedBytes: 32,
      name: 'key',
      lengthMessage: 'AES-256 needs 32 bytes',
    );
    if (nonce.length != 12 || tag.length != 16) {
      throw const FormatException('Invalid AES-256-GCM nonce or tag length.');
    }
    _validateByteValues(nonce, name: 'nonce');
    _validateByteValues(tag, name: 'tag');
    final aad = canonicalJson(_metadataJson());
    final actualAadSha = sha256Hex(utf8.encode(aad));
    if (actualAadSha != aadSha256) {
      throw const FormatException('Artifact metadata AAD hash mismatch.');
    }
    final cipherTextAndTag = Uint8List.fromList([...encryptedPayload, ...tag]);
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(Uint8List.fromList(key)),
          tag.length * 8,
          Uint8List.fromList(nonce),
          Uint8List.fromList(utf8.encode(aad)),
        ),
      );
    final Uint8List payload;
    try {
      payload = cipher.process(cipherTextAndTag);
    } on Object catch (error) {
      throw FormatException('Patch decryption failed: $error');
    }
    if (sha256Hex(payload) != payloadSha256) {
      throw const FormatException('Decrypted payload hash mismatch.');
    }
    return PatchArtifact(
      metadata: metadata,
      payload: payload,
      payloadKind: payloadKind,
      reconstructedSize: reconstructedSize,
    );
  }
}

/// Links base and patch snapshot bytes into a compact patch artifact.
PatchArtifact linkArtifacts({
  required List<int> baseSnapshot,
  required List<int> patchSnapshot,
  required PatchMetadata metadata,
  bool forceFullSnapshot = false,
}) {
  _checkKnownRuntimeMode(metadata.runtimeMode);
  final mustUseFullSnapshot =
      forceFullSnapshot ||
      metadata.runtimeMode == runtimeModeDartBytecodeInterpreter;
  final compact = mustUseFullSnapshot
      ? _CompactPayload(
          kind: payloadKindFullSnapshot,
          payload: List<int>.of(patchSnapshot),
          reconstructedSize: patchSnapshot.length,
        )
      : _compactPayload(baseSnapshot, patchSnapshot);
  return PatchArtifact(
    metadata: metadata,
    payload: compact.payload,
    payloadKind: compact.kind,
    reconstructedSize: compact.reconstructedSize,
  );
}

/// Encrypts a compact patch artifact for secure delivery.
EncryptedPatchArtifact encryptArtifact({
  required PatchArtifact artifact,
  required String keyId,
  required List<int> key,
  required List<int> nonce,
}) {
  _validateKeyBytes(
    key,
    expectedBytes: 32,
    name: 'key',
    lengthMessage: 'AES-256 needs 32 bytes',
  );
  _validateKeyBytes(
    nonce,
    expectedBytes: 12,
    name: 'nonce',
    lengthMessage: 'AES-GCM nonce must be 12 bytes',
  );
  final aad = canonicalJson(artifact.metadata.toJson());
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      true,
      AEADParameters(
        KeyParameter(Uint8List.fromList(key)),
        128,
        Uint8List.fromList(nonce),
        Uint8List.fromList(utf8.encode(aad)),
      ),
    );
  final sealed = cipher.process(Uint8List.fromList(artifact.payload));
  return EncryptedPatchArtifact(
    metadata: artifact.metadata,
    encryptedPayload: sealed.sublist(0, sealed.length - 16),
    payloadKind: artifact.payloadKind,
    reconstructedSize: artifact.reconstructedSize,
    keyId: keyId,
    nonce: nonce,
    tag: sealed.sublist(sealed.length - 16),
    aadSha256: sha256Hex(utf8.encode(aad)),
    payloadSha256: sha256Hex(artifact.payload),
  );
}

/// Verifies that metadata matches the expected target and optional base state.
void verifyMetadata(
  PatchMetadata metadata, {
  required String flavorId,
  required String licenseType,
  String? baseFlavorId,
  String? baseLicenseType,
  bool requireIosAppStoreSafe = false,
  DateTime? now,
  bool allowExpired = false,
}) {
  _checkKnownRuntimeMode(metadata.runtimeMode);
  if (baseFlavorId != null && metadata.baseFlavorId != baseFlavorId) {
    throw StateError(
      'Patch base flavor "${metadata.baseFlavorId}" does not match '
      '"$baseFlavorId".',
    );
  }
  if (baseLicenseType != null && metadata.baseLicenseType != baseLicenseType) {
    throw StateError(
      'Patch base license "${metadata.baseLicenseType}" does not match '
      '"$baseLicenseType".',
    );
  }
  if (metadata.flavorId != flavorId) {
    throw StateError(
      'Patch flavor "${metadata.flavorId}" does not match "$flavorId".',
    );
  }
  if (metadata.licenseType != licenseType) {
    throw StateError(
      'Patch license "${metadata.licenseType}" does not match "$licenseType".',
    );
  }
  if (!allowExpired && metadata.isOfflineExpired(now: now)) {
    throw StateError(
      'Patch offline license expired at ${metadata.offlineExpiresAt}.',
    );
  }
  if (requireIosAppStoreSafe && !metadata.isIosAppStoreSafe) {
    throw StateError(
      'Patch runtime mode "${metadata.runtimeMode}" for target_os '
      '"${metadata.targetOs}" requires runtime executable mapping and is not '
      'safe for iOS App Store delivery.',
    );
  }
}

void _checkKnownRuntimeMode(String runtimeMode) {
  if (!knownRuntimeModes.contains(runtimeMode)) {
    throw StateError('Unsupported patch runtime mode "$runtimeMode".');
  }
}

/// Returns true when a locally installed patch must be removed before startup
/// because its offline license validity has expired.
bool shouldRemoveInstalledPatchOffline(
  PatchMetadata metadata, {
  DateTime? now,
}) => metadata.isOfflineExpired(now: now);

/// Reconstructs final patch snapshot bytes from a compact payload.
List<int> reconstructPatchSnapshot({
  required List<int> baseSnapshot,
  required List<int> payload,
  required String payloadKind,
  required int? reconstructedSize,
}) {
  switch (payloadKind) {
    case payloadKindEmpty:
      if (payload.isNotEmpty) {
        throw const FormatException('Empty payload must have zero bytes.');
      }
      if (reconstructedSize != null &&
          reconstructedSize != baseSnapshot.length) {
        throw const FormatException('Empty payload size mismatch.');
      }
      return List<int>.of(baseSnapshot);
    case payloadKindFullSnapshot:
      if (reconstructedSize != null && reconstructedSize != payload.length) {
        throw const FormatException('Full snapshot size mismatch.');
      }
      return List<int>.of(payload);
    case payloadKindBinaryDiff:
      if (reconstructedSize == null) {
        throw const FormatException(
          'Binary diff payload is missing reconstructed_size.',
        );
      }
      return _applyBinaryDiff(
        baseSnapshot: baseSnapshot,
        diff: payload,
        reconstructedSize: reconstructedSize,
      );
    default:
      throw FormatException('Unsupported payload kind: $payloadKind');
  }
}

/// Encodes [value] as deterministic JSON with sorted map keys.
String canonicalJson(Object? value) {
  Object? normalize(Object? input) {
    if (input is Map) {
      final keys = input.keys.cast<String>().toList()
        ..sort(_compareCodePoints);
      return {for (final key in keys) key: normalize(input[key])};
    }
    if (input is Iterable) {
      return input.map(normalize).toList();
    }
    return input;
  }

  return jsonEncode(normalize(value));
}

int _compareCodePoints(String a, String b) {
  final aa = a.runes.iterator;
  final bb = b.runes.iterator;
  while (true) {
    final hasA = aa.moveNext();
    final hasB = bb.moveNext();
    if (!hasA || !hasB) return hasA ? 1 : (hasB ? -1 : 0);
    if (aa.current != bb.current) return aa.current.compareTo(bb.current);
  }
}

/// Computes a lowercase hexadecimal SHA-256 digest for [bytes].
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Reads a 32-byte AES key from hexadecimal text.
List<int> readKey(String keyHex) {
  return readHexBytes(keyHex, expectedBytes: 32, name: 'AES-256 key');
}

/// Reads a 12-byte AES-GCM nonce from hexadecimal text.
List<int> readNonce(String nonceHex) {
  return readHexBytes(nonceHex, expectedBytes: 12, name: 'AES-GCM nonce');
}

final _hexPattern = RegExp(r'^[0-9a-fA-F]+$');

/// Reads exactly [expectedBytes] bytes from hexadecimal text.
List<int> readHexBytes(
  String hex, {
  required int expectedBytes,
  required String name,
}) {
  final normalized = hex.trim();
  if (normalized.length != expectedBytes * 2 ||
      !_hexPattern.hasMatch(normalized)) {
    throw ArgumentError('$name must be ${expectedBytes * 2} hex characters.');
  }
  return [
    for (var i = 0; i < normalized.length; i += 2)
      int.parse(normalized.substring(i, i + 2), radix: 16),
  ];
}

/// Reads a JSON object from [file].
Map<String, Object?> readJsonFile(File file) =>
    (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();

/// Reads a plain or encrypted patch envelope from its original UTF-8 bytes.
///
/// Field names are decoded and checked for duplicates before reading the
/// format marker. Hash the input bytes directly to verify artifact identity.
Map<String, Object?> readPatchArtifactJson(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf) {
    throw const FormatException('Unexpected BOM in patch artifact.');
  }
  final json = _PatchEnvelopeReader(utf8.decode(bytes)).read();
  final fields = switch (json['format']) {
    artifactFormat => _plainRootFields,
    encryptedArtifactFormat => _encryptedRootFields,
    _ => throw const FormatException('Unsupported patch artifact format.'),
  };
  if (json.keys.any((name) => !fields.contains(name))) {
    throw const FormatException('Unexpected field for patch artifact format.');
  }
  return json;
}

const _knownPayloadKinds = {
  payloadKindEmpty,
  payloadKindFullSnapshot,
  payloadKindBinaryDiff,
};

String _string(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty || !_isArtifactString(value)) {
    throw FormatException('Expected non-empty string field "$key".');
  }
  return value;
}

String? _optionalString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String || !_isArtifactString(value)) {
    throw FormatException('Invalid string field "$key".');
  }
  return value;
}

void _validateKeyBytes(
  List<int> bytes, {
  required int expectedBytes,
  required String name,
  required String lengthMessage,
}) {
  if (bytes.length != expectedBytes) {
    throw ArgumentError.value(bytes.length, '$name.length', lengthMessage);
  }
  _validateByteValues(bytes, name: name);
}

void _validateByteValues(List<int> bytes, {required String name}) {
  if (bytes is! Uint8List && bytes.any((byte) => byte < 0 || byte > 255)) {
    throw ArgumentError.value(name, name, 'Must contain byte values 0..255');
  }
}

String? _optionalIso8601UtcString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String || value.isEmpty) {
    throw FormatException('Expected non-empty string field "$key".');
  }
  return _normalizeIso8601Utc(value, key);
}

const _commonRootFields = {
  'format',
  'metadata',
  'payload_kind',
  'reconstructed_size',
  'payload_sha256',
};

const _plainRootFields = {..._commonRootFields, 'payload_base64'};

const _encryptedRootFields = {
  ..._commonRootFields,
  'encrypted_payload_base64',
  'encryption',
};

const _metadataFields = {
  'app_id',
  'app_build_id',
  'base_flavor_id',
  'base_license_type',
  'flavor_id',
  'license_type',
  'sdk_hash',
  'base_snapshot_hash',
  'patch_snapshot_hash',
  'target_os',
  'target_arch',
  'runtime_mode',
  'obfuscation_map_hash',
  'offline_expires_at',
  'bytecode_profile_id',
};

const _encryptionFields = {
  'algorithm',
  'key_id',
  'nonce_base64',
  'tag_base64',
  'aad_sha256',
};

Map<String, Object?> _envelopeObject(
  Map<String, Object?> json,
  String field,
) {
  final value = json[field];
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw FormatException('Expected object field "$field".');
  }
  return value.cast<String, Object?>();
}

void _validateEnvelopeFields(
  Map<String, Object?> json,
  Set<String> allowed,
) {
  for (final MapEntry(:key, :value) in json.entries) {
    if (!allowed.contains(key)) {
      throw const FormatException('Unknown encrypted artifact field.');
    }
    if (identical(allowed, _encryptedRootFields)) {
      if (key == 'metadata' || key == 'encryption') continue;
      if (key == 'reconstructed_size') {
        if (value is! int || value < 0) {
          throw const FormatException('Invalid reconstructed size.');
        }
        continue;
      }
    }
    if (value is! String || !_isArtifactString(value)) {
      throw FormatException('Invalid string field "$key".');
    }
  }
}

bool _isArtifactString(String value) {
  for (var i = 0; i < value.length; ++i) {
    final unit = value.codeUnitAt(i);
    if (unit < 0x20 || unit == 0x7f) return false;
    if (unit < 0xd800 || unit > 0xdfff) continue;
    if (unit >= 0xdc00 || i + 1 == value.length) return false;
    final trail = value.codeUnitAt(++i);
    if (trail < 0xdc00 || trail > 0xdfff) return false;
  }
  return true;
}

List<int> _decodeCanonicalBase64(String raw, String field) {
  final bytes = base64Decode(raw);
  if (base64Encode(bytes) != raw) {
    throw FormatException('Non-canonical base64 in "$field".');
  }
  return bytes;
}

List<int> _decodeFixedBase64(
  Map<String, Object?> json,
  String field,
  int size,
) {
  final bytes = _decodeCanonicalBase64(_string(json, field), field);
  if (bytes.length != size) {
    throw FormatException('Invalid decoded size of "$field".');
  }
  return bytes;
}

final _encryptedExpiryPattern = RegExp(
  '^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})'
  r'(?:\.[0-9]{1,9})?Z$',
);

void _validateEncryptedExpiry(String value) {
  const error = FormatException(
    'Expected a UTC calendar timestamp for "offline_expires_at".',
  );
  final match = _encryptedExpiryPattern.firstMatch(value);
  if (match == null || match.end != value.length) throw error;
  int field(int i) => int.parse(match[i]!);
  // DateTime.parse normalizes invalid dates. Check the calendar before using
  // its microsecond truncation for comparisons.
  final date = DateTime.parse(value);
  if (field(1) < 1970 ||
      date.year != field(1) ||
      date.month != field(2) ||
      date.day != field(3) ||
      date.hour != field(4) ||
      date.minute != field(5) ||
      date.second != field(6)) {
    throw error;
  }
}

/// Reads only the known root fields and the two possible child objects.
class _PatchEnvelopeReader {
  _PatchEnvelopeReader(this._text);

  final String _text;
  int _cursor = 0;

  Map<String, Object?> read() {
    final result = _readObject({..._plainRootFields, ..._encryptedRootFields});
    _skipWhitespace();
    if (_cursor != _text.length) throw _malformed;
    return result;
  }

  static const _malformed = FormatException(
    'Malformed patch artifact JSON envelope.',
  );

  Map<String, Object?> _readObject(Set<String> allowed) {
    final result = <String, Object?>{};
    _skipWhitespace();
    if (!_take(0x7b)) throw _malformed; // {
    _skipWhitespace();
    if (_take(0x7d)) return result; // }
    do {
      _skipWhitespace();
      final name = _readString(
        maxSourceLength: 6 * 'encrypted_payload_base64'.length,
      );
      if (!allowed.contains(name) || result.containsKey(name)) {
        throw _malformed;
      }
      _skipWhitespace();
      if (!_take(0x3a)) throw _malformed; // :
      _skipWhitespace();
      result[name] = switch (name) {
        'metadata' => _readObject(_metadataFields),
        'encryption' => _readObject(_encryptionFields),
        'reconstructed_size' => _readSize(),
        _ => _readString(),
      };
      _skipWhitespace();
      if (_take(0x7d)) return result;
    } while (_take(0x2c)); // ,
    throw _malformed;
  }

  int _readSize() {
    final start = _cursor;
    while (_cursor < _text.length) {
      final unit = _text.codeUnitAt(_cursor);
      if (unit < 0x30 || unit > 0x39) break;
      if (_cursor - start == 19) throw _malformed;
      ++_cursor;
    }
    if (_cursor - start > 1 && _text.codeUnitAt(start) == 0x30) {
      throw _malformed;
    }
    return int.tryParse(_text.substring(start, _cursor)) ?? (throw _malformed);
  }

  String _readString({int? maxSourceLength}) {
    if (!_take(0x22)) throw _malformed; // "
    final start = _cursor;
    var hasEscape = false;
    while (_cursor < _text.length) {
      if (maxSourceLength != null && _cursor - start > maxSourceLength) {
        throw _malformed;
      }
      final unit = _text.codeUnitAt(_cursor++);
      if (unit == 0x22) {
        if (!hasEscape) return _text.substring(start, _cursor - 1);
        final value = jsonDecode(_text.substring(start - 1, _cursor)) as String;
        if (!_isArtifactString(value)) throw _malformed;
        return value;
      }
      if (unit < 0x20 || unit == 0x7f) throw _malformed;
      if (unit == 0x5c) {
        // Backslash.
        hasEscape = true;
        ++_cursor;
      }
    }
    throw _malformed;
  }

  void _skipWhitespace() {
    while (_cursor < _text.length) {
      switch (_text.codeUnitAt(_cursor)) {
        case 0x09:
        case 0x0a:
        case 0x0d:
        case 0x20:
          ++_cursor;
        default:
          return;
      }
    }
  }

  bool _take(int unit) {
    if (_cursor == _text.length || _text.codeUnitAt(_cursor) != unit) {
      return false;
    }
    ++_cursor;
    return true;
  }
}

final _bytecodeProfileIdPattern = RegExp(r'^sha256:[0-9a-f]{64}$');

String? _optionalBytecodeProfileId(Map<String, Object?> json) {
  if (!json.containsKey('bytecode_profile_id')) return null;
  final value = json['bytecode_profile_id'];
  if (value is! String || !_bytecodeProfileIdPattern.hasMatch(value)) {
    throw const FormatException(
      'Expected "bytecode_profile_id" to be "sha256:" followed by 64 '
      'lowercase hex digits.',
    );
  }
  return value;
}

String _normalizeIso8601Utc(String value, String name) {
  _validateEncryptedExpiry(value);
  return DateTime.parse(value).toUtc().toIso8601String();
}

_CompactPayload _compactPayload(
  List<int> baseSnapshot,
  List<int> patchSnapshot,
) {
  if (_listEquals(baseSnapshot, patchSnapshot)) {
    return _CompactPayload(
      kind: payloadKindEmpty,
      payload: const [],
      reconstructedSize: patchSnapshot.length,
    );
  }

  final diff = _encodeBinaryDiff(
    baseSnapshot: baseSnapshot,
    patchSnapshot: patchSnapshot,
  );
  if (diff.length < patchSnapshot.length) {
    return _CompactPayload(
      kind: payloadKindBinaryDiff,
      payload: diff,
      reconstructedSize: patchSnapshot.length,
    );
  }
  return _CompactPayload(
    kind: payloadKindFullSnapshot,
    payload: List<int>.of(patchSnapshot),
    reconstructedSize: patchSnapshot.length,
  );
}

class _CompactPayload {
  const _CompactPayload({
    required this.kind,
    required this.payload,
    required this.reconstructedSize,
  });

  final String kind;
  final List<int> payload;
  final int reconstructedSize;
}

List<int> _encodeBinaryDiff({
  required List<int> baseSnapshot,
  required List<int> patchSnapshot,
}) {
  const magic = [0x4f, 0x41, 0x50, 0x44, 0x31]; // OAPD1.
  const equalGapToKeep = 16;
  final chunks = <_DiffChunk>[];
  var cursor = 0;
  while (cursor < patchSnapshot.length) {
    final baseByte = cursor < baseSnapshot.length ? baseSnapshot[cursor] : null;
    if (baseByte == patchSnapshot[cursor]) {
      cursor++;
      continue;
    }

    final start = cursor;
    var lastDifferent = cursor;
    var equalRun = 0;
    cursor++;
    while (cursor < patchSnapshot.length) {
      final baseAtCursor = cursor < baseSnapshot.length
          ? baseSnapshot[cursor]
          : null;
      if (baseAtCursor == patchSnapshot[cursor]) {
        equalRun++;
        if (equalRun > equalGapToKeep) {
          break;
        }
      } else {
        equalRun = 0;
        lastDifferent = cursor;
      }
      cursor++;
    }

    final end = lastDifferent + 1;
    chunks.add(_DiffChunk(start, patchSnapshot.sublist(start, end)));
    cursor = end;
  }

  final size =
      magic.length +
      8 +
      4 +
      chunks.fold<int>(
        0,
        (total, chunk) => total + 8 + 4 + chunk.bytes.length,
      );
  final output = Uint8List(size);
  var offset = 0;
  output.setRange(offset, offset + magic.length, magic);
  offset += magic.length;
  _writeUint64(output, offset, patchSnapshot.length);
  offset += 8;
  _writeUint32(output, offset, chunks.length);
  offset += 4;
  for (final chunk in chunks) {
    _writeUint64(output, offset, chunk.offset);
    offset += 8;
    _writeUint32(output, offset, chunk.bytes.length);
    offset += 4;
    output.setRange(offset, offset + chunk.bytes.length, chunk.bytes);
    offset += chunk.bytes.length;
  }
  return output;
}

const _maxBinaryDiffOutputSize = 512 * 1024 * 1024;

List<int> _applyBinaryDiff({
  required List<int> baseSnapshot,
  required List<int> diff,
  required int reconstructedSize,
}) {
  const magic = [0x4f, 0x41, 0x50, 0x44, 0x31]; // OAPD1.
  if (reconstructedSize < 0 || reconstructedSize > _maxBinaryDiffOutputSize) {
    throw const FormatException('Invalid binary diff reconstructed size.');
  }
  if (diff.length < magic.length + 8 + 4) {
    throw const FormatException('Binary diff payload is too short.');
  }
  for (var i = 0; i < magic.length; i++) {
    if (diff[i] != magic[i]) {
      throw const FormatException('Invalid binary diff magic.');
    }
  }
  var cursor = magic.length;
  final targetSize = _readUint64(diff, cursor);
  cursor += 8;
  if (targetSize < 0 || targetSize != reconstructedSize) {
    throw const FormatException('Binary diff target size mismatch.');
  }
  final chunkCount = _readUint32(diff, cursor);
  cursor += 4;

  // Validate all chunk bounds and trailing bytes before allocating output.
  final chunks = <({int offset, int length, int dataOffset})>[];
  for (var i = 0; i < chunkCount; i++) {
    if (diff.length - cursor < 12) {
      throw const FormatException('Truncated binary diff chunk header.');
    }
    final chunkOffset = _readUint64(diff, cursor);
    cursor += 8;
    final chunkLength = _readUint32(diff, cursor);
    cursor += 4;
    if (chunkOffset < 0 ||
        chunkLength < 0 ||
        chunkOffset > reconstructedSize ||
        chunkLength > reconstructedSize - chunkOffset ||
        chunkLength > diff.length - cursor) {
      throw const FormatException('Invalid binary diff chunk bounds.');
    }
    chunks.add((offset: chunkOffset, length: chunkLength, dataOffset: cursor));
    cursor += chunkLength;
  }
  if (cursor != diff.length) {
    throw const FormatException('Unexpected trailing binary diff data.');
  }

  final output = Uint8List(reconstructedSize);
  final copied = baseSnapshot.length < reconstructedSize
      ? baseSnapshot.length
      : reconstructedSize;
  output.setRange(0, copied, baseSnapshot);

  for (final chunk in chunks) {
    output.setRange(
      chunk.offset,
      chunk.offset + chunk.length,
      diff,
      chunk.dataOffset,
    );
  }
  return output;
}

class _DiffChunk {
  const _DiffChunk(this.offset, this.bytes);

  final int offset;
  final List<int> bytes;
}

void _writeUint32(Uint8List output, int offset, int value) {
  output[offset] = value & 0xff;
  output[offset + 1] = (value >> 8) & 0xff;
  output[offset + 2] = (value >> 16) & 0xff;
  output[offset + 3] = (value >> 24) & 0xff;
}

void _writeUint64(Uint8List output, int offset, int value) {
  for (var i = 0; i < 8; i++) {
    output[offset + i] = (value >> (8 * i)) & 0xff;
  }
}

int _readUint32(List<int> input, int offset) {
  return input[offset] |
      (input[offset + 1] << 8) |
      (input[offset + 2] << 16) |
      (input[offset + 3] << 24);
}

int _readUint64(List<int> input, int offset) {
  var value = 0;
  for (var i = 0; i < 8; i++) {
    value |= input[offset + i] << (8 * i);
  }
  return value;
}

bool _listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
