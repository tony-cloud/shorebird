import 'package:json_annotation/json_annotation.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';

part 'shorebird_yaml.g.dart';

/// The patch verification mode for the app.
@JsonEnum(fieldRename: FieldRename.snake)
enum PatchVerification {
  /// Verify the patch signature and hash before installing and loading.
  strict,

  /// Verify the patch signature and hash before installing, but not when
  /// loading from cache.
  installOnly,
}

/// Whether device patch-check control responses must be authenticated.
@JsonEnum(fieldRename: FieldRename.snake)
enum PatchResponseVerification {
  /// Accept legacy patch-check responses without authentication.
  optional,

  /// Require signatures bound to the request nonce and release context.
  required,
}

/// Default warning threshold in bytes for total patched asset size (5 MiB).
const int defaultAssetWarnSizeBytes = 5 * 1024 * 1024;

/// {@template assets_config}
/// Asset patching configuration in `shorebird.yaml`.
/// {@endtemplate}
@JsonSerializable(anyMap: true, disallowUnrecognizedKeys: true)
class AssetsConfig {
  /// {@macro assets_config}
  const AssetsConfig({
    this.ignore,
    this.warnSizeBytes,
    this.maxSizeBytes,
  });

  /// Creates an [AssetsConfig] from a JSON map.
  factory AssetsConfig.fromJson(Map<dynamic, dynamic> json) =>
      _$AssetsConfigFromJson(json);

  /// Converts this [AssetsConfig] to a JSON map.
  Map<String, dynamic> toJson() => _$AssetsConfigToJson(this);

  /// Glob patterns matched against canonical `flutter_assets` keys to exclude
  /// from asset patches.
  final List<String>? ignore;

  /// Optional warning threshold in bytes for total patched asset size.
  /// Defaults to [defaultAssetWarnSizeBytes] (5 MiB) when unset.
  final int? warnSizeBytes;

  /// Optional hard-stop limit in bytes for total patched asset size.
  final int? maxSizeBytes;
}

/// {@template shorebird_yaml}
/// A Shorebird configuration file which contains metadata about the app.
/// {@endtemplate}
@JsonSerializable(anyMap: true, disallowUnrecognizedKeys: true)
class ShorebirdYaml {
  /// {@macro shorebird_yaml}
  const ShorebirdYaml({
    required this.appId,
    this.flavors,
    this.selectionProtocol,
    this.baseUrl,
    this.updateServiceCaDer,
    this.updateServiceSpkiPins,
    this.autoUpdate,
    this.nativePatchMaxBytes,
    this.patchVerification,
    this.patchResponseVerification,
    this.aotPatchRuntimeMode,
    this.aotPatchStructuralUpdates,
    this.aotPatchFullReplacement,
    this.aotPatchBytecodePath,
    this.aotPatchKeyId,
    this.aotPatchKeyHex,
    this.aotPatchAppBuildId,
    this.aotPatchBaseFlavorId,
    this.aotPatchBaseLicenseType,
    this.aotPatchFlavorId,
    this.aotPatchLicenseType,
    this.aotPatchSdkHash,
    this.aotPatchBaseSnapshotHash,
    this.aotPatchObfuscationMapHash,
    this.aotPatchOfflineExpiresAt,
    this.crashReporting,
    this.flutterVersionValue,
    this.assets,
  });

  /// Creates a [ShorebirdYaml] from a JSON map.
  factory ShorebirdYaml.fromJson(Map<dynamic, dynamic> json) {
    final protocol = json['selection_protocol'];
    if (json.containsKey('selection_protocol') &&
        (protocol is! int || !const {1, 2, 3}.contains(protocol))) {
      throw const FormatException(
        'selection_protocol must be integer 1, 2 or 3.',
      );
    }
    if (json.containsKey('update_service_ca_der')) {
      try {
        if (selectionV3Base64(json['update_service_ca_der'], 8192).isEmpty) {
          throw const FormatException('empty certificate');
        }
      } on FormatException {
        throw CheckedFromJsonException(
          json,
          'update_service_ca_der',
          'ShorebirdYaml',
          'update_service_ca_der must be a nonempty canonical base64 string.',
        );
      }
    }
    if (json.containsKey('update_service_spki_pins')) {
      final rawPins = json['update_service_spki_pins'];
      if (rawPins is! String || rawPins.isEmpty || rawPins.length > 512) {
        throw CheckedFromJsonException(
          json,
          'update_service_spki_pins',
          'ShorebirdYaml',
          'update_service_spki_pins must be a bounded comma-separated list of '
              'sha256/<base64> SPKI pins.',
        );
      }
      final parts = rawPins.split(',');
      if (parts.length < 2 || parts.length > 8) {
        throw CheckedFromJsonException(
          json,
          'update_service_spki_pins',
          'ShorebirdYaml',
          'update_service_spki_pins requires between 2 and 8 distinct pins '
              '(current + backup).',
        );
      }
      final seen = <String>{};
      for (final part in parts) {
        if (!part.startsWith('sha256/')) {
          throw CheckedFromJsonException(
            json,
            'update_service_spki_pins',
            'ShorebirdYaml',
            'update_service_spki_pins entries must start with sha256/.',
          );
        }
        final b64 = part.substring('sha256/'.length);
        try {
          if (b64.length != 44 || selectionV3Base64(b64, 32).length != 32) {
            throw const FormatException('invalid pin digest');
          }
        } on FormatException {
          throw CheckedFromJsonException(
            json,
            'update_service_spki_pins',
            'ShorebirdYaml',
            'update_service_spki_pins entries must be 44-character canonical '
                'base64 SHA-256 digests.',
          );
        }
        if (!seen.add(b64)) {
          throw CheckedFromJsonException(
            json,
            'update_service_spki_pins',
            'ShorebirdYaml',
            'update_service_spki_pins must not contain duplicate pins.',
          );
        }
      }
    }
    if (json.containsKey('native_patch_max_bytes')) {
      final value = json['native_patch_max_bytes'];
      // Validate the checked-in release policy before generated num.toInt can
      // truncate a double or saturate an out-of-range JSON number.
      if (value is! int || value <= 0 || value > 0x7fffffffffffffff) {
        throw CheckedFromJsonException(
          json,
          'native_patch_max_bytes',
          'ShorebirdYaml',
          'native_patch_max_bytes must be a positive integer no greater than '
              '9223372036854775807.',
        );
      }
    }
    final yaml = _$ShorebirdYamlFromJson(json);
    if (json.containsKey('aot_patch_structural_updates') &&
        json['aot_patch_structural_updates'] is! bool) {
      throw CheckedFromJsonException(
        json,
        'aot_patch_structural_updates',
        'ShorebirdYaml',
        'aot_patch_structural_updates must be a boolean.',
      );
    }
    if ((yaml.aotPatchStructuralUpdates ?? false) &&
        yaml.aotPatchRuntimeMode != 'dart-bytecode-interpreter') {
      throw CheckedFromJsonException(
        json,
        'aot_patch_structural_updates',
        'ShorebirdYaml',
        'aot_patch_structural_updates requires '
            'aot_patch_runtime_mode: dart-bytecode-interpreter.',
      );
    }
    if (json.containsKey('aot_patch_full_replacement') &&
        json['aot_patch_full_replacement'] is! bool) {
      throw CheckedFromJsonException(
        json,
        'aot_patch_full_replacement',
        'ShorebirdYaml',
        'aot_patch_full_replacement must be a boolean.',
      );
    }
    if ((yaml.aotPatchFullReplacement ?? false) &&
        (yaml.aotPatchRuntimeMode != 'dart-bytecode-interpreter' ||
            (yaml.aotPatchStructuralUpdates ?? false))) {
      throw CheckedFromJsonException(
        json,
        'aot_patch_full_replacement',
        'ShorebirdYaml',
        'Full replacement requires the interpreter runtime '
            'and cannot be combined with additive structural updates.',
      );
    }
    return yaml;
  }

  /// Converts this [ShorebirdYaml] to a JSON map.
  Map<String, dynamic> toJson() => _$ShorebirdYamlToJson(this);

  /// The base app id.
  ///
  /// Example:
  /// `"8d3155a8-a048-4820-acca-824d26c29b71"`
  final String appId;

  /// Immutable installed release protocol; omission retains v1.
  @JsonKey(includeIfNull: false)
  final int? selectionProtocol;

  /// A map of flavor names to app ids.
  ///
  /// Will be `null` for apps with no flavors.
  ///
  /// Example:
  /// ```json
  /// {
  ///   "development": "8d3155a8-a048-4820-acca-824d26c29b71",
  ///   "production": "d458e87a-7362-4386-9eeb-629db2af413a"
  /// }
  /// ```
  final Map<String, String>? flavors;

  /// The base url used to check for updates.
  final String? baseUrl;

  /// Optional private update service root in checked-in shorebird.yaml.
  @JsonKey(includeIfNull: false)
  final String? updateServiceCaDer;

  /// Optional comma-separated first-party SPKI SHA-256 pins (current + backup).
  @JsonKey(includeIfNull: false)
  final String? updateServiceSpkiPins;

  /// Whether or not to automatically update the app.
  final bool? autoUpdate;

  /// Optional expanded native image budget in the checked-in shorebird.yaml.
  /// The release policy must be a positive integer
  /// no greater than 9223372036854775807.
  @JsonKey(includeIfNull: false)
  final int? nativePatchMaxBytes;

  /// The patch verification mode for the app.
  final PatchVerification? patchVerification;

  /// Whether patch-check offers and rollback instructions require signatures.
  final PatchResponseVerification? patchResponseVerification;

  /// Runtime mode used for open AOT patch artifacts.
  final String? aotPatchRuntimeMode;

  /// Opts an interpreter baseline into compatible declaration updates.
  /// This immutable release capability defaults to body-only updates.
  @JsonKey(includeIfNull: false)
  final bool? aotPatchStructuralUpdates;

  /// Replaces the complete application domain at boot in a new native release.
  @JsonKey(includeIfNull: false)
  final bool? aotPatchFullReplacement;

  /// Path to a full Dart bytecode patch payload for the iOS interpreter route.
  final String? aotPatchBytecodePath;

  /// Key id used to encrypt open AOT patch artifacts.
  final String? aotPatchKeyId;

  /// Development-only AES-256 key used to encrypt open AOT patch artifacts.
  final String? aotPatchKeyHex;

  /// App build id to bind into open AOT patch artifacts.
  final String? aotPatchAppBuildId;

  /// Optional source flavor id this patch can replace.
  final String? aotPatchBaseFlavorId;

  /// Optional source license type this patch can replace.
  final String? aotPatchBaseLicenseType;

  /// Target flavor id after the patch is applied.
  final String? aotPatchFlavorId;

  /// Target license type after the patch is applied.
  final String? aotPatchLicenseType;

  /// SDK hash expected by the runtime for open AOT patch artifacts.
  final String? aotPatchSdkHash;

  /// Base bytecode snapshot hash expected by the runtime.
  final String? aotPatchBaseSnapshotHash;

  /// Optional obfuscation map hash expected by the runtime.
  final String? aotPatchObfuscationMapHash;

  /// Optional offline expiration timestamp for the patch artifact.
  final String? aotPatchOfflineExpiresAt;

  /// Whether or not to enable crash reporting for the app.
  @JsonKey(includeIfNull: false)
  final bool? crashReporting;

  /// `flutter_version` as a YAML parser reads it, which can be wrong:
  /// `flutter_version: 3.40` is the number 3.4. Declared so the key is
  /// accepted; read the pin with `findFlutterPin` (flutter_pin.dart), which
  /// reads the text written.
  @JsonKey(name: 'flutter_version', includeToJson: false)
  final Object? flutterVersionValue;

  /// Optional asset patching configuration (`assets` in `shorebird.yaml`).
  @JsonKey(includeIfNull: false)
  final AssetsConfig? assets;
}

/// Extension on [ShorebirdYaml] to get the app id for a specific flavor.
extension AppIdExtension on ShorebirdYaml {
  /// Returns the app id for the given flavor.
  String getAppId({String? flavor}) {
    if (flavor == null || flavors == null) return appId;
    return flavors![flavor] ?? appId;
  }

  /// Why [flavor] can't be used with this project, or null if it can.
  ///
  /// [getAppId] falls back to the default app id for a flavor it doesn't
  /// know, so a mistyped `--flavor` must be rejected with this before the
  /// app id is used.
  String? unknownFlavorError(String? flavor) {
    if (flavor == null) return null;
    final projectFlavors = flavors;
    if (projectFlavors == null) {
      return '''The project does not have any flavors defined (no "flavors" in shorebird.yaml), but --flavor was provided. Re-run without --flavor, or run "shorebird init" to detect flavors.''';
    }
    if (!projectFlavors.containsKey(flavor)) {
      return '''This project does not have a flavor named "$flavor". Pass one of: ${projectFlavors.keys.join(', ')} (from "flavors" in shorebird.yaml).''';
    }
    return null;
  }
}
