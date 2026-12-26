import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart'
    show AotLinkSupplement, runtimeModeIosAotLink;
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/native_selection_archive.dart';
import 'package:shorebird_cli/src/archive_analysis/release_selection_archive.dart';
import 'package:shorebird_cli/src/artifact_builder/ios_bytecode_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/executables/ios_linker.dart';
import 'package:shorebird_cli/src/selection_v3/apple_package.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_cli/src/selection_v3/update_service_trust.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:yaml/yaml.dart';

final _token = RegExp(
  r'^shorebird_build_manifest: v([23])\.([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)\n?$',
);
final _digested = RegExp(r'^sha256:[0-9a-f]{64}$');
const _deployment = {
  'android': 'android-installed-signers',
  'ios': 'ios-signed-distribution',
  'linux': 'linux-protected-deployment',
  'macos': 'macos-team',
  'windows': 'windows-authenticode-engine',
};
const _platformArches = {
  'android': {'aarch64', 'arm', 'x86', 'x86_64'},
  'ios': {'aarch64'},
  'linux': {'aarch64', 'x86_64'},
  'macos': {'aarch64', 'x86_64'},
  'windows': {'aarch64', 'x86_64'},
};

/// Verified packaged YAML and the independent P3 signer/trust that produced it.
final class V3PackagedManifest {
  const V3PackagedManifest(
    this.digest,
    this.signer,
    this.trust,
    this.nativeLimit,
    this.baselineComparisonDigest,
  );

  final String digest;
  final String signer;
  final SelectionV3Trust trust;
  final int nativeLimit;

  /// Binds the verified manifest, trust token and signed configuration except
  /// for the projected baseline hash. Publication always uses [digest].
  final String? baselineComparisonDigest;
}

/// Checks a bounded packaged P3 manifest against the verified producer and
/// measured release scope. Final host certification remains with Flutter tools.
V3PackagedManifest verifyV3PackagedManifest({
  required List<int> yamlBytes,
  required List<int> pin,
  required SelectionV3Json release,
  required ReleaseSelectionScope scope,
  required int minDelegations,
  String? expectedDigest,
  int? publicationTime,
  bool production = true,
}) {
  requireV3(
    yamlBytes.length <= selectionV3YamlBytes,
    'malformed',
    'compiled YAML length',
  );
  final String text;
  try {
    text = utf8.decode(yamlBytes);
  } on FormatException {
    throw const SelectionV3Exception('malformed', 'compiled YAML encoding');
  }
  requireV3(
    text.isNotEmpty &&
        yamlBytes.length == utf8.encode(text).length &&
        !text.contains('\u0000'),
    'malformed',
    'compiled YAML encoding',
  );
  final lineEnd = text.endsWith('\n') ? text.length - 1 : text.length;
  requireV3(lineEnd > 0, 'malformed', 'missing final P3 manifest token');
  final lastLine = text.lastIndexOf('\n', lineEnd - 1) + 1;
  final match = _token.firstMatch(text.substring(lastLine));
  requireV3(match != null, 'malformed', 'missing final P3 manifest token');
  final profile = release['security_profile'];
  final diversified = profile == 'hardened-diversified';
  final contract = diversified ? 3 : 2;
  requireV3(match![1] == '$contract', 'scope_mismatch', 'P3 manifest contract');
  final bytes = selectionV3Base64(match[2], 16 * 1024, url: true);
  final signature = selectionV3Base64(match[3], 64, exact: 64, url: true);
  final trustBytes = selectionV3Base64(
    match[4],
    selectionV3TrustBytes,
    url: true,
  );
  final trust = verifySelectionV3Trust(
    decodeSelectionV3Json(trustBytes, maximum: selectionV3TrustBytes),
    pin,
    minimum: minDelegations,
    production: production,
  );
  final manifest = selectionV3Object(
    decodeSelectionV3Json(bytes, maximum: 16 * 1024, canonical: true),
  );
  final config = text.substring(0, lastLine);
  final digest = selectionV3Digest(bytes);
  final fields = {
    'schema',
    'contract_version',
    'security_profile',
    'toolchain_id',
    'development_exceptions',
    'modules',
    'package_identity',
    'config_sha256',
    'signer_key_id',
    'delegations_sha256',
    if (diversified) 'diversification_profile_id',
  };
  requireV3(
    manifest.length == fields.length &&
        manifest.keys.every(fields.contains) &&
        manifest['schema'] == 'open-shorebird.build-manifest' &&
        manifest['contract_version'] == contract &&
        manifest['security_profile'] == profile &&
        manifest['toolchain_id'] == release['toolchain_id'] &&
        manifest['diversification_profile_id'] ==
            release['diversification_profile_id'] &&
        manifest['delegations_sha256'] == trust.buildDigest &&
        manifest['config_sha256'] == selectionV3Digest(utf8.encode(config)) &&
        (expectedDigest == null || expectedDigest == digest) &&
        manifest['development_exceptions'] is bool &&
        (!production || manifest['development_exceptions'] == false),
    'scope_mismatch',
    'P3 manifest scope, policy or exact digest',
  );
  final signer = manifest['signer_key_id'];
  if (signer is! String) {
    throw const SelectionV3Exception('malformed', 'missing build signer');
  }
  trust.verifyBuildManifest(signer, bytes, signature, at: publicationTime);

  final Object? decoded;
  try {
    decoded = loadYaml(config);
  } on YamlException {
    throw const SelectionV3Exception('malformed', 'invalid compiled YAML');
  }
  if (decoded is! YamlMap) {
    throw const SelectionV3Exception('malformed', 'compiled YAML map');
  }
  final yaml = decoded;
  try {
    verifyShorebirdSignedUpdateServiceTrust(
      yaml,
      config,
      DateTime.fromMillisecondsSinceEpoch(
        (publicationTime ?? v3Now) * 1000,
        isUtc: true,
      ),
    );
  } on FormatException catch (error) {
    throw SelectionV3Exception('malformed', error.message);
  }
  final expected = <String, Object?>{
    'app_id': release['app_id'],
    'aot_patch_app_build_id': release['release_version'],
    'security_profile': profile,
    'security_contract_version': contract,
    'toolchain_id': release['toolchain_id'],
    'selection_protocol': 3,
    'patch_verification': 'strict',
    'patch_response_verification': 'required',
  };
  requireV3(
    expected.entries.every((entry) => yaml[entry.key] == entry.value) &&
        (yaml['security_development_exceptions'] ?? false) ==
            manifest['development_exceptions'] &&
        yaml['diversification_profile_id'] ==
            release['diversification_profile_id'] &&
        (diversified || !yaml.containsKey('diversification_profile_id')) &&
        !yaml.containsKey('shorebird_build_manifest') &&
        !yaml.containsKey('aot_patch_key_hex'),
    'scope_mismatch',
    'P3 authenticated YAML policy',
  );
  for (final name in [
    'app_id',
    'base_url',
    'patch_verification',
    'patch_response_verification',
    'auto_update',
  ]) {
    if (!yaml.containsKey(name)) continue;
    final value = yaml[name];
    requireV3(
      (name == 'auto_update' ? value is bool : value is String) &&
          RegExp(
            '^[ \t]*$name[ \t]*:[ \t]*${RegExp.escape('$value')}[ \t]*\\r?\$',
            multiLine: true,
          ).hasMatch(config),
      'scope_mismatch',
      'P3 flat YAML scalar',
    );
  }
  if (yaml.containsKey('patch_public_key')) {
    requireV3(
      selectionV3Base64(yaml['patch_public_key'], 16 * 1024).isNotEmpty,
      'malformed',
      'empty legacy key',
    );
  }
  final baseUrl = yaml['base_url'];
  requireV3(baseUrl is String, 'scope_mismatch', 'missing P3 base URL');
  selectionV3HttpsUrl(baseUrl! as String);

  final moduleKeys = <Object?>{};
  for (final module in selectionV3Objects(manifest['modules'])) {
    final measurement = module['measurement'];
    requireV3(
      module.length == 3 &&
          module['platform'] == scope.platform &&
          (_platformArches[scope.platform]?.contains(module['arch']) ??
              false) &&
          measurement is String &&
          _digested.hasMatch(measurement) &&
          moduleKeys.add(module['arch']),
      'scope_mismatch',
      'P3 module membership',
    );
  }
  requireV3(
    moduleKeys.contains(scope.arch),
    'scope_mismatch',
    'no P3 module for requested architecture',
  );
  final declaration = yaml['deployment_trust'];
  requireV3(
    (declaration == _deployment[scope.platform] ||
            (!production &&
                declaration == 'development-fixture' &&
                manifest['development_exceptions'] == true)) &&
        config.split('\n').contains('deployment_trust: $declaration'),
    'scope_mismatch',
    'P3 deployment declaration',
  );
  final native = scope.runtimeProfile == 'native-aot';
  final linked = scope.runtimeProfile == runtimeModeIosAotLink;
  if (linked) {
    requireV3(
      profile == 'hardened' &&
          scope.platform == 'ios' &&
          scope.arch == 'aarch64' &&
          (!yaml.containsKey('aot_patch_structural_updates') ||
              yaml['aot_patch_structural_updates'] == false) &&
          (!yaml.containsKey('aot_patch_full_replacement') ||
              yaml['aot_patch_full_replacement'] == false) &&
          !yaml.keys.whereType<String>().any(
            (key) =>
                key.startsWith('aot_patch_') &&
                !const {
                  'aot_patch_runtime_mode',
                  'aot_patch_app_build_id',
                  'aot_patch_structural_updates',
                  'aot_patch_full_replacement',
                }.contains(key),
          ),
      'scope_mismatch',
      'linked iOS runtime policy',
    );
  }
  requireV3(
    (yaml['aot_patch_runtime_mode'] ?? 'native-aot') ==
            (native || linked
                ? scope.runtimeProfile
                : 'dart-bytecode-interpreter') &&
        yaml['aot_patch_base_snapshot_hash'] ==
            (native || linked ? null : scope.baseArtifactHash) &&
        yaml['aot_patch_host_abi'] == scope.hostAbiHash &&
        (yaml['aot_patch_full_replacement'] ?? false) ==
            (scope.runtimeProfile == 'interpreter-full') &&
        (yaml['aot_patch_structural_updates'] ?? false) ==
            (scope.runtimeProfile == 'interpreter-structural'),
    'scope_mismatch',
    'P3 runtime profile or baseline',
  );
  final limit = yaml['native_patch_max_bytes'] ?? selectionV3NativeBytes;
  requireV3(limit is int && limit > 0, 'malformed', 'P3 native byte ceiling');
  if (yaml.containsKey('native_patch_max_bytes')) {
    requireV3(
      RegExp(
        '^native_patch_max_bytes:[ \t]*$limit[ \t]*\\r?\$',
        multiLine: true,
      ).hasMatch(config),
      'malformed',
      'P3 native byte ceiling encoding',
    );
  }
  String? baselineComparisonDigest;
  if (scope.runtimeProfile == 'interpreter-full') {
    // Use the parsed value's span so a matching hash elsewhere in the signed
    // config (for example, in another policy field) still affects the diff.
    final span = yaml.nodes['aot_patch_base_snapshot_hash']!.span;
    final normalizedConfig = config.replaceRange(
      span.start.offset,
      span.end.offset,
      '',
    );
    baselineComparisonDigest = selectionV3JsonDigest({
      'manifest': {...manifest}..remove('config_sha256'),
      'config': selectionV3Digest(utf8.encode(normalizedConfig)),
      'trust': match[4],
    });
  }
  return V3PackagedManifest(
    digest,
    signer,
    trust,
    limit as int,
    baselineComparisonDigest,
  );
}

/// Each verified target includes exact YAML and its draft artifact associations.
final class V3PackageEvidence {
  const V3PackageEvidence(
    this.scope,
    this.manifest,
    this.yaml,
    this.primary,
    this.supplement, {
    this.aotLinkBase,
  });

  final ReleaseSelectionScope scope;
  final V3PackagedManifest manifest;
  final List<int> yaml;
  final ReleaseArtifact primary;
  final ReleaseArtifact? supplement;

  /// Original authenticated App.link used to measure the signed IPA.
  final File? aotLinkBase;

  SelectionV3Json get target => {
    for (final field in selectionV3TargetScopeFields)
      field: scope.toJson()[field],
    'manifest_sha256': manifest.digest,
    'primary': {'sha256': primary.hash, 'size': '${primary.size}'},
    'supplement': switch (supplement) {
      final artifact? => {'sha256': artifact.hash, 'size': '${artifact.size}'},
      null => null,
    },
  };

  SelectionV3Json association(String id) => {
    'target_id': id,
    'release_artifact_id': '${primary.id}',
    'supplement_artifact_id': supplement == null ? null : '${supplement!.id}',
    'compiled_yaml': base64.encode(yaml),
  };
}

String _archiveKind(String platform, String arch) => switch (platform) {
  'android' => 'aab',
  'ios' => 'xcarchive',
  'macos' => 'app',
  'linux' => arch == 'aarch64' ? 'bundle_aarch64' : 'bundle',
  'windows' => arch == 'aarch64' ? 'win_archive_aarch64' : 'win_archive',
  _ => throw const SelectionV3Exception(
    'scope_mismatch',
    'unsupported release platform',
  ),
};

String _supplementKind(String platform, String arch) =>
    '${platform}_supplement${(platform == 'linux' || platform == 'windows') && arch == 'aarch64' ? '_aarch64' : ''}';

String _string(SelectionV3Json map, String name) => map[name]! as String;

/// Measures original package evidence by exact immutable artifact association
/// for patches, or by the stock platform upload kinds for initial admission.
final class V3PackageSet {
  V3PackageSet({
    required this.producer,
    required this.release,
    required this.artifacts,
    required this.platform,
    required this.directory,
    required this.nativeLimit,
  });

  final V3Producer producer;
  final SelectionV3Json release;
  final List<ReleaseArtifact> artifacts;
  final ReleasePlatform platform;
  final Directory directory;
  final int? nativeLimit;
  final _files = <int, File>{};
  final _inspections = <int, ({FileSystemEntity package, String stage})>{};

  bool get native => NativeSelectionArchive.platforms.contains(platform.name);

  File file(ReleaseArtifact artifact) => _files[artifact.id]!;

  ({FileSystemEntity package, String stage}) inspection(
    ReleaseArtifact artifact,
  ) => _inspections.putIfAbsent(
    artifact.id,
    () => v3PrimaryInspection(file(artifact), platform, directory),
  );

  Iterable<String> stagedArches() sync* {
    if (platform == ReleasePlatform.android ||
        platform == ReleasePlatform.ios ||
        platform == ReleasePlatform.macos) {
      return;
    }
    for (final arch in _platformArches[platform.name]!) {
      if (artifacts.any(
        (artifact) => artifact.arch == _archiveKind(platform.name, arch),
      ))
        yield arch;
    }
  }

  ReleaseArtifact? _find(String arch) {
    final matches = artifacts.where((item) => item.arch == arch).toList();
    requireV3(
      matches.length <= 1,
      'scope_mismatch',
      'duplicate release artifact kind',
    );
    return matches.firstOrNull;
  }

  ReleaseArtifact _byId(String id) {
    final matches = artifacts.where((item) => '${item.id}' == id).toList();
    requireV3(
      matches.length == 1,
      'scope_mismatch',
      'missing or duplicate associated release artifact',
    );
    return matches.single;
  }

  Future<File> _download(
    ReleaseArtifact item,
    String ext,
    Object? signedBlob,
  ) async {
    final size = item.size;
    requireV3(
      size > 0 && size <= selectionV3PackageBytes,
      'malformed',
      'release artifact size',
    );
    if (signedBlob case final SelectionV3Json blob) {
      requireV3(
        blob['size'] == '$size' && blob['sha256'] == item.hash,
        'scope_mismatch',
        'associated artifact differs from the signed target blob',
      );
    }
    if (_files[item.id] case final found?) return found;
    selectionV3HttpsUrl(item.url);
    final file = await artifactManager.downloadPresignedArtifact(
      item.url,
      expectedSize: size,
      outputPath: '${directory.path}/${item.id}$ext',
    );
    requireV3(
      file.lengthSync() == size &&
          (await sha256.bind(file.openRead()).first).toString() == item.hash,
      'scope_mismatch',
      'downloaded release artifact hash or size mismatch',
    );
    return _files[item.id] = file;
  }

  Future<List<V3PackageEvidence>> measure(
    List<String> arches, {
    SelectionV3Authority? authority,
    Map<String, SelectionV3Json>? associations,
    bool publication = false,
  }) async {
    final requested = arches.toSet();
    requireV3(
      requested.isNotEmpty &&
          requested.length == arches.length &&
          (_platformArches[platform.name]?.containsAll(requested) ?? false),
      'scope_mismatch',
      'invalid package architecture set',
    );
    final staged = stagedArches().toSet();
    if (publication && staged.isNotEmpty) {
      requireV3(
        staged.length == arches.length && staged.containsAll(arches),
        'scope_mismatch',
        'complete every staged platform architecture before activation',
      );
    }
    final result = <V3PackageEvidence>[];
    for (final arch in arches) {
      final targetEntry = authority?.targets.entries
          .where(
            (item) =>
                item.value['platform'] == platform.name &&
                item.value['arch'] == arch,
          )
          .firstOrNull;
      requireV3(
        authority == null || targetEntry != null,
        'scope_mismatch',
        'target is absent from authority',
      );
      final target = targetEntry?.value;
      final uploads = targetEntry == null
          ? null
          : associations![targetEntry.key]!;
      final primary = uploads == null
          ? _find(_archiveKind(platform.name, arch)) ??
                switch (platform) {
                  ReleasePlatform.android => _find('aar'),
                  ReleasePlatform.ios => _find('xcframework'),
                  _ => null,
                }
          : _byId(_string(uploads, 'release_artifact_id'));
      requireV3(
        primary != null,
        'scope_mismatch',
        'missing staged primary artifact',
      );
      final supplementKind = switch (primary!.arch) {
        'aar' => 'aar_supplement',
        'xcframework' => 'ios_framework_supplement',
        _ => _supplementKind(platform.name, arch),
      };
      final supplement = uploads == null
          ? _find(supplementKind)
          : switch (uploads['supplement_artifact_id']) {
              final String id => _byId(id),
              _ => null,
            };
      final package = await _download(
        primary,
        switch (primary.arch) {
          'aar' => '.aar',
          'aab' => '.aab',
          'xcframework' => '.xcframework.zip',
          'xcarchive' => '.xcarchive.zip',
          'app' => '.app.zip',
          _ => '.zip',
        },
        target?['primary'],
      );
      final supplementFile = supplement == null
          ? null
          : await _download(supplement, '.zip', target?['supplement']);
      final measured = await measureV3Package(
        producer: producer,
        release: release,
        platform: platform,
        arch: arch,
        packageArches: platform == ReleasePlatform.android ? arches : [arch],
        primary: package,
        inspectedPackage: inspection(primary).package,
        supplement: supplementFile,
        releaseId: primary.releaseId,
        nativeLimit: nativeLimit,
        expectedDigest: target?['manifest_sha256'] as String?,
        publication: publication,
      );
      final manifest = measured.manifest;
      final scope = measured.scope;
      if (scope.runtimeProfile == runtimeModeIosAotLink) {
        requireV3(
          primary.arch == 'xcarchive' &&
              primary.platform == ReleasePlatform.ios &&
              supplement?.arch == 'ios_supplement' &&
              supplement?.platform == ReleasePlatform.ios &&
              supplement?.releaseId == primary.releaseId,
          'scope_mismatch',
          'linked iOS publication requires the original xcarchive '
              'and supplement',
        );
      }
      final encodedYaml = measured.yaml;
      final evidence = V3PackageEvidence(
        scope,
        manifest,
        encodedYaml,
        primary,
        supplement,
        aotLinkBase: measured.aotLinkBase,
      );
      if (authority != null) {
        requireV3(
          selectionV3TargetId(release, evidence.target) == targetEntry!.key,
          'scope_mismatch',
          'measured package target differs from the signed target',
        );
        authority.checkObserved(manifest.trust);
        requireV3(
          !authority.revoked.contains(manifest.signer),
          'signer_revoked',
          'admitted build signer revoked',
        );
      } else {
        producer.trust.checkPrefix(manifest.trust);
      }
      result.add(evidence);
    }
    return result;
  }
}

/// Measures a private package snapshot and verifies its original baseline.
Future<
  ({
    ReleaseSelectionScope scope,
    V3PackagedManifest manifest,
    List<int> yaml,
    File? aotLinkBase,
  })
>
measureV3Package({
  required V3Producer producer,
  required SelectionV3Json release,
  required ReleasePlatform platform,
  required String arch,
  required List<String> packageArches,
  required File primary,
  FileSystemEntity? inspectedPackage,
  required File? supplement,
  required int? nativeLimit,
  String? expectedDigest,
  bool publication = false,
  bool enforceNativeLimit = true,
  int? releaseId,
}) async {
  final native = NativeSelectionArchive.platforms.contains(platform.name);
  final appId = _string(release, 'app_id');
  final version = _string(release, 'release_version');
  File? linkedBinary;
  List<int>? yaml;
  void capture(List<int> bytes) {
    final last = yaml;
    requireV3(
      last == null || selectionV3Digest(last) == selectionV3Digest(bytes),
      'scope_mismatch',
      'packaged loader manifest disagreement',
    );
    yaml = bytes;
  }

  final scope = native
      ? NativeSelectionArchive.verify(
          primary,
          appId: appId,
          version: version,
          platform: platform.name,
          arches: packageArches,
          expectedNativePatchMaxBytes: nativeLimit,
          verifyNativePatchMaxBytes: enforceNativeLimit,
          protocol: 3,
          component: primary.path.endsWith('.aar'),
          onCompiledYaml: capture,
        )[arch]!
      : ReleaseSelectionArchive.verifyPackage(
          inspectedPackage ?? primary,
          appId: appId,
          version: version,
          platform: platform.name,
          arch: arch,
          protocol: 3,
          onCompiledYaml: capture,
          onAotLinkBinary: (file) => linkedBinary = file,
        );
  if (!native && linkedBinary == null) {
    requireV3(
      supplement != null,
      'scope_mismatch',
      'interpreter baseline supplement required',
    );
    final supplementManifest = ReleaseSelectionArchive.verifySupplement(
      supplement!,
      scope,
      protocol: 3,
    );
    IosBytecodeBuilder.validateCompiledPolicy(
      inspectedPackage ?? primary,
      supplementManifest,
    );
  }
  final encodedYaml = yaml!;
  final manifest = verifyV3PackagedManifest(
    yamlBytes: encodedYaml,
    release: release,
    scope: scope,
    pin: producer.pin,
    minDelegations: producer.toolchain.minDelegationsVersion,
    expectedDigest: expectedDigest,
    publicationTime: publication ? v3Now : null,
  );
  File? aotLinkBase;
  if (linkedBinary case final binary?) {
    requireV3(
      supplement != null &&
          (!enforceNativeLimit ||
              manifest.nativeLimit == (nativeLimit ?? selectionV3NativeBytes)),
      'scope_mismatch',
      'linked iOS release needs its original supplement and native byte limit',
    );
    aotLinkBase = await verifyV3AotLinkBaseline(
      binary: binary,
      supplement: supplement!,
      scope: scope,
      releaseId: releaseId,
      scratch: inspectedPackage!.parent,
    );
  }
  return (
    scope: scope,
    manifest: manifest,
    yaml: encodedYaml,
    aotLinkBase: aotLinkBase,
  );
}

/// Reconstructs the exact updater base from the archived App and its sidecar.
/// The returned sidecar remains in the caller's private verification directory.
Future<File> verifyV3AotLinkBaseline({
  required File binary,
  required File supplement,
  required ReleaseSelectionScope scope,
  required Directory scratch,
  int? releaseId,
}) async {
  final directory = scratch.createTempSync('linked-release-');
  await artifactManager.extractReleaseSupplement(
    zipFile: supplement,
    outputDirectory: directory,
  );
  final record = AotLinkSupplement.verify(directory);
  final metadata = selectionV3Object(
    decodeSelectionV3Json(
      readV3File(
        File(p.join(directory.path, AotLinkSupplement.manifestFileName)),
        selectionV3ControlBytes,
      ),
    ),
  );
  final baseLink = File(p.join(directory.path, AotLinkSupplement.linkFileName));
  requireV3(
    metadata['runtime_mode'] == runtimeModeIosAotLink &&
        record.appBuildId == scope.releaseVersion &&
        (record.releaseId ?? 0) > 0 &&
        (releaseId == null || record.releaseId == releaseId) &&
        record.files.values.every((file) => file.size > 0) &&
        FileSystemEntity.typeSync(binary.path, followLinks: false) ==
            FileSystemEntityType.file &&
        (await sha256.bind(binary.openRead()).first).toString() ==
            record.files[AotLinkSupplement.releaseBinaryFileName]!.sha256,
    'scope_mismatch',
    'the linked supplement differs from the archived iOS release',
  );
  await iosLinker.prepareManaged();
  final info = await iosLinker.info(base: binary.path, baseLink: baseLink.path);
  final diffBase = File(p.join(scratch.path, 'App.diffbase'));
  if (diffBase.existsSync()) diffBase.deleteSync();
  await iosLinker.diffBase(
    base: binary.path,
    baseLink: baseLink.path,
    out: diffBase.path,
  );
  requireV3(
    info.format == 'macho' &&
        info.textSize == record.textImageSize &&
        info.textSha256 == record.releaseTextSha256 &&
        diffBase.lengthSync() > info.textSize &&
        (await sha256.bind(diffBase.openRead()).first).toString() ==
            scope.baseArtifactHash,
    'scope_mismatch',
    'the iOS data and text images differ from the packaged release scope',
  );
  return baseLink;
}

/// Presents a private Apple archive as the layout Flutter's verifier expects.
/// Root approval and export continue to use the original file.
({FileSystemEntity package, String stage}) v3PrimaryInspection(
  File primary,
  ReleasePlatform platform,
  Directory privateDirectory,
) {
  if (platform == ReleasePlatform.ios || platform == ReleasePlatform.macos) {
    final package = materializeV3ApplePackage(primary, privateDirectory);
    return (
      package: package,
      stage: package.path.endsWith('.xcframework') ? 'component' : 'build',
    );
  }
  return (
    package: primary,
    stage: primary.path.endsWith('.aar') ? 'component' : 'build',
  );
}
