// GENERATED CODE - DO NOT MODIFY BY HAND

// Generated serialization uses intentionally dynamic conversion helpers.
// ignore_for_file: implicit_dynamic_parameter, require_trailing_commas, cast_nullable_to_non_nullable, lines_longer_than_80_chars, strict_raw_type, unnecessary_lambdas

part of 'shorebird_yaml.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

AssetsConfig _$AssetsConfigFromJson(Map json) => $checkedCreate(
  'AssetsConfig',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const ['ignore', 'warn_size_bytes', 'max_size_bytes'],
    );
    final val = AssetsConfig(
      ignore: $checkedConvert(
        'ignore',
        (v) => (v as List<dynamic>?)?.map((e) => e as String).toList(),
      ),
      warnSizeBytes: $checkedConvert(
        'warn_size_bytes',
        (v) => (v as num?)?.toInt(),
      ),
      maxSizeBytes: $checkedConvert(
        'max_size_bytes',
        (v) => (v as num?)?.toInt(),
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'warnSizeBytes': 'warn_size_bytes',
    'maxSizeBytes': 'max_size_bytes',
  },
);

Map<String, dynamic> _$AssetsConfigToJson(AssetsConfig instance) =>
    <String, dynamic>{
      'ignore': instance.ignore,
      'warn_size_bytes': instance.warnSizeBytes,
      'max_size_bytes': instance.maxSizeBytes,
    };

ShorebirdYaml _$ShorebirdYamlFromJson(Map json) => $checkedCreate(
  'ShorebirdYaml',
  json,
  ($checkedConvert) {
    $checkKeys(
      json,
      allowedKeys: const [
        'app_id',
        'selection_protocol',
        'flavors',
        'base_url',
        'update_service_ca_der',
        'update_service_spki_pins',
        'auto_update',
        'native_patch_max_bytes',
        'patch_verification',
        'patch_response_verification',
        'aot_patch_runtime_mode',
        'aot_patch_structural_updates',
        'aot_patch_full_replacement',
        'aot_patch_bytecode_path',
        'aot_patch_key_id',
        'aot_patch_key_hex',
        'aot_patch_app_build_id',
        'aot_patch_base_flavor_id',
        'aot_patch_base_license_type',
        'aot_patch_flavor_id',
        'aot_patch_license_type',
        'aot_patch_sdk_hash',
        'aot_patch_base_snapshot_hash',
        'aot_patch_obfuscation_map_hash',
        'aot_patch_offline_expires_at',
        'crash_reporting',
        'flutter_version',
        'assets',
      ],
    );
    final val = ShorebirdYaml(
      appId: $checkedConvert('app_id', (v) => v as String),
      flavors: $checkedConvert(
        'flavors',
        (v) => (v as Map?)?.map((k, e) => MapEntry(k as String, e as String)),
      ),
      selectionProtocol: $checkedConvert(
        'selection_protocol',
        (v) => (v as num?)?.toInt(),
      ),
      baseUrl: $checkedConvert('base_url', (v) => v as String?),
      updateServiceCaDer: $checkedConvert(
        'update_service_ca_der',
        (v) => v as String?,
      ),
      updateServiceSpkiPins: $checkedConvert(
        'update_service_spki_pins',
        (v) => v as String?,
      ),
      autoUpdate: $checkedConvert('auto_update', (v) => v as bool?),
      nativePatchMaxBytes: $checkedConvert(
        'native_patch_max_bytes',
        (v) => (v as num?)?.toInt(),
      ),
      patchVerification: $checkedConvert(
        'patch_verification',
        (v) => $enumDecodeNullable(_$PatchVerificationEnumMap, v),
      ),
      patchResponseVerification: $checkedConvert(
        'patch_response_verification',
        (v) => $enumDecodeNullable(_$PatchResponseVerificationEnumMap, v),
      ),
      aotPatchRuntimeMode: $checkedConvert(
        'aot_patch_runtime_mode',
        (v) => v as String?,
      ),
      aotPatchStructuralUpdates: $checkedConvert(
        'aot_patch_structural_updates',
        (v) => v as bool?,
      ),
      aotPatchFullReplacement: $checkedConvert(
        'aot_patch_full_replacement',
        (v) => v as bool?,
      ),
      aotPatchBytecodePath: $checkedConvert(
        'aot_patch_bytecode_path',
        (v) => v as String?,
      ),
      aotPatchKeyId: $checkedConvert('aot_patch_key_id', (v) => v as String?),
      aotPatchKeyHex: $checkedConvert('aot_patch_key_hex', (v) => v as String?),
      aotPatchAppBuildId: $checkedConvert(
        'aot_patch_app_build_id',
        (v) => v as String?,
      ),
      aotPatchBaseFlavorId: $checkedConvert(
        'aot_patch_base_flavor_id',
        (v) => v as String?,
      ),
      aotPatchBaseLicenseType: $checkedConvert(
        'aot_patch_base_license_type',
        (v) => v as String?,
      ),
      aotPatchFlavorId: $checkedConvert(
        'aot_patch_flavor_id',
        (v) => v as String?,
      ),
      aotPatchLicenseType: $checkedConvert(
        'aot_patch_license_type',
        (v) => v as String?,
      ),
      aotPatchSdkHash: $checkedConvert(
        'aot_patch_sdk_hash',
        (v) => v as String?,
      ),
      aotPatchBaseSnapshotHash: $checkedConvert(
        'aot_patch_base_snapshot_hash',
        (v) => v as String?,
      ),
      aotPatchObfuscationMapHash: $checkedConvert(
        'aot_patch_obfuscation_map_hash',
        (v) => v as String?,
      ),
      aotPatchOfflineExpiresAt: $checkedConvert(
        'aot_patch_offline_expires_at',
        (v) => v as String?,
      ),
      crashReporting: $checkedConvert('crash_reporting', (v) => v as bool?),
      flutterVersionValue: $checkedConvert('flutter_version', (v) => v),
      assets: $checkedConvert(
        'assets',
        (v) => v == null ? null : AssetsConfig.fromJson(v as Map),
      ),
    );
    return val;
  },
  fieldKeyMap: const {
    'appId': 'app_id',
    'selectionProtocol': 'selection_protocol',
    'baseUrl': 'base_url',
    'updateServiceCaDer': 'update_service_ca_der',
    'updateServiceSpkiPins': 'update_service_spki_pins',
    'autoUpdate': 'auto_update',
    'nativePatchMaxBytes': 'native_patch_max_bytes',
    'patchVerification': 'patch_verification',
    'patchResponseVerification': 'patch_response_verification',
    'aotPatchRuntimeMode': 'aot_patch_runtime_mode',
    'aotPatchStructuralUpdates': 'aot_patch_structural_updates',
    'aotPatchFullReplacement': 'aot_patch_full_replacement',
    'aotPatchBytecodePath': 'aot_patch_bytecode_path',
    'aotPatchKeyId': 'aot_patch_key_id',
    'aotPatchKeyHex': 'aot_patch_key_hex',
    'aotPatchAppBuildId': 'aot_patch_app_build_id',
    'aotPatchBaseFlavorId': 'aot_patch_base_flavor_id',
    'aotPatchBaseLicenseType': 'aot_patch_base_license_type',
    'aotPatchFlavorId': 'aot_patch_flavor_id',
    'aotPatchLicenseType': 'aot_patch_license_type',
    'aotPatchSdkHash': 'aot_patch_sdk_hash',
    'aotPatchBaseSnapshotHash': 'aot_patch_base_snapshot_hash',
    'aotPatchObfuscationMapHash': 'aot_patch_obfuscation_map_hash',
    'aotPatchOfflineExpiresAt': 'aot_patch_offline_expires_at',
    'crashReporting': 'crash_reporting',
    'flutterVersionValue': 'flutter_version',
  },
);

Map<String, dynamic> _$ShorebirdYamlToJson(
  ShorebirdYaml instance,
) => <String, dynamic>{
  'app_id': instance.appId,
  'selection_protocol': ?instance.selectionProtocol,
  'flavors': instance.flavors,
  'base_url': instance.baseUrl,
  'update_service_ca_der': ?instance.updateServiceCaDer,
  'update_service_spki_pins': ?instance.updateServiceSpkiPins,
  'auto_update': instance.autoUpdate,
  'native_patch_max_bytes': ?instance.nativePatchMaxBytes,
  'patch_verification': _$PatchVerificationEnumMap[instance.patchVerification],
  'patch_response_verification':
      _$PatchResponseVerificationEnumMap[instance.patchResponseVerification],
  'aot_patch_runtime_mode': instance.aotPatchRuntimeMode,
  'aot_patch_structural_updates': ?instance.aotPatchStructuralUpdates,
  'aot_patch_full_replacement': ?instance.aotPatchFullReplacement,
  'aot_patch_bytecode_path': instance.aotPatchBytecodePath,
  'aot_patch_key_id': instance.aotPatchKeyId,
  'aot_patch_key_hex': instance.aotPatchKeyHex,
  'aot_patch_app_build_id': instance.aotPatchAppBuildId,
  'aot_patch_base_flavor_id': instance.aotPatchBaseFlavorId,
  'aot_patch_base_license_type': instance.aotPatchBaseLicenseType,
  'aot_patch_flavor_id': instance.aotPatchFlavorId,
  'aot_patch_license_type': instance.aotPatchLicenseType,
  'aot_patch_sdk_hash': instance.aotPatchSdkHash,
  'aot_patch_base_snapshot_hash': instance.aotPatchBaseSnapshotHash,
  'aot_patch_obfuscation_map_hash': instance.aotPatchObfuscationMapHash,
  'aot_patch_offline_expires_at': instance.aotPatchOfflineExpiresAt,
  'crash_reporting': ?instance.crashReporting,
  'assets': ?instance.assets?.toJson(),
};

const _$PatchVerificationEnumMap = {
  PatchVerification.strict: 'strict',
  PatchVerification.installOnly: 'install_only',
};

const _$PatchResponseVerificationEnumMap = {
  PatchResponseVerification.optional: 'optional',
  PatchResponseVerification.required: 'required',
};
