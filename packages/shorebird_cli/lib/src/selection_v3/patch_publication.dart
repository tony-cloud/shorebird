import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart'
    show runtimeModeIosAotLink;
import 'package:shorebird_cli/src/archive_analysis/native_selection_archive.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/patch/macos_patcher.dart';
import 'package:shorebird_cli/src/commands/patch/patcher.dart';
import 'package:shorebird_cli/src/config/config.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform/desktop_architecture.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_cli/src/selection_v3/publication_journal.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';

/// Patch publication starts with immutable package and signer verification,
/// before cache updates, SDK installation, builds and reservations.
final class V3PatchPublication {
  V3PatchPublication._(
    this.appId,
    this.release,
    this.producer,
    this.identity,
    this.authority,
    this.signer,
    this.packages,
    this.evidence,
    this.associations,
  );

  final String appId;
  final Release release;
  final V3Producer producer;
  final SelectionV3Json identity;
  final SelectionV3Authority authority;
  final V3ArtifactSigner signer;
  final V3PackageSet packages;
  final List<V3PackageEvidence> evidence;
  final Map<String, SelectionV3Json> associations;

  static CodePushClient get _client => codePushClientWrapper.codePushClient;

  File get primary => packages.file(evidence.first.primary);
  File? get supplement => switch (evidence.first.supplement) {
    final artifact? => packages.file(artifact),
    null => null,
  };

  /// Validates the producer, current authority, and exact admitted baselines.
  static Future<V3PatchPublication> prepare({
    required String appId,
    required Release release,
    required Patcher patcher,
    required Directory directory,
  }) async {
    V3Producer.checkRevision(release);
    final producer = V3Producer.load();
    final identity = producer.release(appId, release.version);
    final remote = await _client.getUpdateAuthority(
      appId: appId,
      releaseId: release.id,
    );
    requireV3(
      remote != null,
      'trust_unverified',
      'release has no registered update authority',
    );
    final authority = producer.verifyAuthority(remote!, identity);
    final associations = verifySelectionV3Associations(
      authority,
      remote['targets'],
    );
    final signer = producer.artifactSigner(authority);
    final targetPlatform = patcher.releaseType.releasePlatform;
    final natives = NativeSelectionArchive.platforms.contains(
      targetPlatform.name,
    );
    final arches = switch (targetPlatform) {
      ReleasePlatform.android => [
        for (final target in authority.targets.values)
          if (target['platform'] == targetPlatform.name)
            target['arch']! as String,
      ],
      ReleasePlatform.windows || ReleasePlatform.linux => [
        DesktopArchitecture.native(targetPlatform.name).arch,
      ],
      ReleasePlatform.macos => [
        (patcher as MacosPatcher).interpreterArchitecture.arch,
      ],
      _ => ['aarch64'],
    };
    final yaml = shorebirdEnv.getShorebirdYaml()!;
    final platformEnvironment = platform.environment;
    final runtime = _runtime(yaml, native: natives);
    for (final arch in arches) {
      final targets = authority.targets.values.where(
        (entry) =>
            entry['platform'] == targetPlatform.name && entry['arch'] == arch,
      );
      requireV3(
        targets.length == 1,
        'scope_mismatch',
        'producer target is absent from release authority',
      );
      final target = targets.single;
      final base =
          platformEnvironment['SHOREBIRD_AOT_PATCH_BASE_SNAPSHOT_HASH'] ??
          yaml.aotPatchBaseSnapshotHash;
      final abi = platformEnvironment['SHOREBIRD_AOT_HOST_ABI'];
      requireV3(
        target['runtime_profile'] == runtime &&
            (base == null || target['base_artifact_hash'] == base) &&
            (abi == null || target['host_abi_hash'] == abi) &&
            (yaml.aotPatchAppBuildId == null ||
                yaml.aotPatchAppBuildId == release.version),
        'scope_mismatch',
        'configured patch runtime, baseline or build ID differs from authority',
      );
    }
    final artifacts = await _client.getReleaseArtifacts(
      appId: appId,
      releaseId: release.id,
      platform: targetPlatform,
    );
    final packages = V3PackageSet(
      producer: producer,
      release: identity,
      artifacts: artifacts,
      platform: targetPlatform,
      directory: directory,
      nativeLimit: yaml.nativePatchMaxBytes,
    );
    final evidence = await packages.measure(
      arches,
      authority: authority,
      associations: associations,
    );
    requireV3(
      evidence.every(
        (item) => item.primary.arch == patcher.primaryReleaseArtifactArch,
      ),
      'scope_mismatch',
      'use the patch command for the admitted package kind',
    );
    if (runtime == runtimeModeIosAotLink) {
      final linked = evidence.single;
      requireV3(
        linked.primary.releaseId == release.id &&
            linked.aotLinkBase != null &&
            linked.scope.runtimeProfile == runtimeModeIosAotLink,
        'scope_mismatch',
        'the linked supplement is not from this release',
      );
      patcher
        ..nativeSelectionScopes = {linked.scope.arch: linked.scope}
        ..nativeArtifactLimit = linked.manifest.nativeLimit;
    }
    if (natives) {
      final primary = packages.file(evidence.first.primary);
      final libraries = NativeSelectionArchive.baselines(
        primary,
        targetPlatform.name,
        arches,
        component: primary.path.endsWith('.aar'),
      );
      patcher
        ..nativeSelectionScopes = {
          for (final item in evidence) item.scope.arch: item.scope,
        }
        ..nativeSelectionBaselines = libraries
        ..nativeArtifactLimit = evidence.first.manifest.nativeLimit
        ..nativeBaselinePaths = {
          if (targetPlatform == ReleasePlatform.android)
            for (final entry in libraries.entries)
              entry.key: (File(
                '${directory.path}/base-${entry.key}',
              )..writeAsBytesSync(entry.value)).path,
        };
    }
    return V3PatchPublication._(
      appId,
      release,
      producer,
      identity,
      authority,
      signer,
      packages,
      evidence,
      associations,
    );
  }

  static String _runtime(ShorebirdYaml yaml, {required bool native}) => native
      ? 'native-aot'
      : yaml.aotPatchRuntimeMode == runtimeModeIosAotLink
      ? runtimeModeIosAotLink
      : (yaml.aotPatchFullReplacement ?? false)
      ? 'interpreter-full'
      : (yaml.aotPatchStructuralUpdates ?? false)
      ? 'interpreter-structural'
      : 'interpreter-body';

  Future<SelectionV3Authority> _recheck() async {
    final current = await _client.getUpdateAuthority(
      appId: appId,
      releaseId: release.id,
    );
    requireV3(
      current != null,
      'trust_unverified',
      'release authority is unavailable',
    );
    final latest = producer.verifyAuthority(
      current!,
      identity,
      previous: authority,
    );
    requireV3(
      latest.digest == authority.digest &&
          selectionV3JsonDigest(
                verifySelectionV3Associations(latest, current['targets']),
              ) ==
              selectionV3JsonDigest(associations),
      'authority_conflict',
      'release authority changed during patch publication. Retry with the current authority.',
    );
    latest.artifactKey(signer.id, [v3Now]);
    return latest;
  }

  /// Open recovery state after authenticating the exact installed release.
  V3PublicationJournal openJournal(
    Directory directory, {
    required String variant,
    required String channel,
    required Map<String, String> mappingRevisions,
  }) => V3PublicationJournal.open(directory, {
    'operation': 'patch',
    'release': identity,
    'release_id': '${release.id}',
    'flutter_revision': release.flutterRevision,
    'authority_sha256': authority.digest,
    'targets': {
      for (final item in evidence)
        item.scope.arch:
            associations[selectionV3TargetId(identity, item.target)],
    },
    'variant': variant,
    'channel': channel,
    'mapping_revisions': mappingRevisions,
  }, apiBase: _client.apiBaseUri);

  /// Reserves the patch number before any artifact statement is authored.
  Future<CreatePatchResponse> reserve(V3PublicationJournal journal) async {
    final current = await _recheck();
    final body = journal.request('reserve', () => v3Mutation(current));
    final receipt = await _receipt(
      journal,
      'reserve',
      body,
      () => _client.reserveV3Patch(
        appId: appId,
        releaseId: release.id,
        body: body,
      ),
    );
    return CreatePatchResponse(
      id: int.parse(receipt['patch_id']! as String),
      number: int.parse(receipt['patch_number']! as String),
    );
  }

  /// Snapshot every transport and its verified envelope before uploading any.
  Future<void> saveArtifacts(
    V3PublicationJournal journal,
    CreatePatchResponse reservation,
    Iterable<PatchArtifactBundle> artifacts, {
    required String variant,
  }) async {
    final packagesByArch = {for (final item in evidence) item.scope.arch: item};
    final entries = artifacts.toList();
    requireV3(
      entries.length == packagesByArch.length &&
          entries
              .map((item) => item.arch)
              .toSet()
              .containsAll(packagesByArch.keys),
      'scope_mismatch',
      'patch must produce every requested target',
    );
    final envelopes = <String, Object?>{};
    for (final artifact in entries) {
      final package = packagesByArch[artifact.arch]!;
      final target = package.target;
      final transportEncrypted = selectionV3UsesTransportEncryption(
        target['runtime_profile'],
      );
      final installedSize = artifact.installedSize;
      requireV3(
        artifact.variantId == variant &&
            artifact.licenseType != null &&
            (artifact.artifactKeyId == null) == transportEncrypted &&
            installedSize != null &&
            installedSize > 0,
        'scope_mismatch',
        'patch artifact metadata differs from the requested variant',
      );
      final expiry = validateV3ContentExpiry(artifact.offlineExpiresAt);
      final issued = v3Now;
      requireV3(
        expiry == null || int.parse(expiry) > issued,
        'artifact_unapproved',
        'patch content has expired',
      );
      final source = File(artifact.path);
      final transportSize = await source.length();
      requireV3(
        transportSize > 0 &&
            transportSize <= selectionV3PatchBytes &&
            transportSize == artifact.size,
        'malformed',
        'patch transport exceeds the byte limit or changed',
      );
      final snapshot = journal.transport(artifact.arch);
      await source.copy(snapshot.path);
      snapshot.openSync(mode: FileMode.append)
        ..flushSync()
        ..closeSync();
      requireV3(
        await snapshot.length() == transportSize,
        'malformed',
        'patch transport changed while preparing the snapshot',
      );
      final transportDigest = (await sha256.bind(snapshot.openRead()).first)
          .toString();
      // The statement measures the compiler's reconstructed output separately
      // from the publisher's compressed transport.
      final statement = <String, Object?>{
        'schema': 'open-shorebird.patch-artifact',
        'version': 3,
        'release': identity,
        'target_id': selectionV3TargetId(identity, target),
        for (final name in selectionV3TargetScopeFields) name: target[name],
        'patch_number': '${reservation.number}',
        'variant_id': variant,
        'license_type': artifact.licenseType,
        'format': selectionV3ArtifactFormat(target['runtime_profile']),
        'encryption': transportEncrypted
            ? 'transport-aes-256-gcm'
            : 'artifact-aes-256-gcm',
        'artifact_key_id': artifact.artifactKeyId,
        'offline_expires_at': expiry,
        'artifact': {'sha256': artifact.hash, 'size': '$installedSize'},
        'transport': {'sha256': transportDigest, 'size': '$transportSize'},
        'issued_at': '$issued',
        'signer_key_id': signer.id,
      };
      final signed = await signer.sign(statement);
      final current = await _recheck();
      verifySelectionV3Statement(
        signed,
        current,
        v3Now,
        nativeLimit: package.manifest.nativeLimit,
        registering: true,
      );
      envelopes[artifact.arch] = signed;
    }
    journal.record('envelopes', envelopes);
  }

  /// Resume the saved reservation and exact transports through completion.
  Future<CreatePatchResponse> publish(
    V3PublicationJournal journal, {
    required String variant,
    required String channel,
    required Map<String, String> mappingRevisions,
  }) async {
    final reservation = await reserve(journal);
    final patchId = '${reservation.id}';
    final envelopes = selectionV3Object(journal.read('envelopes'));
    final current = await _recheck();
    final statements = <SelectionV3Json>[];
    for (final package in evidence) {
      final arch = package.scope.arch;
      final signed = envelopes[arch];
      final verified = verifySelectionV3Statement(
        signed,
        current,
        v3Now,
        nativeLimit: package.manifest.nativeLimit,
        registering: true,
      );
      final statement = verified.payload;
      final transport = selectionV3Object(statement['transport']);
      final snapshot = journal.transport(arch);
      requireV3(
        statement['target_id'] ==
                selectionV3TargetId(identity, package.target) &&
            statement['patch_number'] == '${reservation.number}' &&
            statement['variant_id'] == variant &&
            snapshot.existsSync() &&
            '${await snapshot.length()}' == transport['size'] &&
            (await sha256.bind(snapshot.openRead()).first).toString() ==
                transport['sha256'],
        'publication_state',
        'saved patch transport or approval differs from the reservation',
      );
      statements.add(statement);
    }
    for (final package in evidence) {
      final arch = package.scope.arch;
      final signed = envelopes[arch];
      final authority = await _recheck();
      final verified = verifySelectionV3Statement(
        signed,
        authority,
        v3Now,
        nativeLimit: package.manifest.nativeLimit,
        registering: true,
      );
      final createStep = 'create:$arch';
      final uploadStep = 'uploaded:$arch';
      final finalizeStep = 'finalize:$arch';
      final registration = journal.request(
        createStep,
        () => {...v3Mutation(authority), 'statement': signed},
      );
      final fields = {'statement_sha256': verified.digest};
      var pending = journal.read('receipt:$createStep');
      if (journal.read(uploadStep) != true) {
        // Refresh a staging URL using the original request until upload is
        // confirmed. The URL is never written to the journal.
        final grant = await _control(
          () => _client.createV3PatchArtifact(
            appId: appId,
            patchId: patchId,
            body: registration,
          ),
        );
        verifyV3Receipt(registration, grant, sameFields: fields);
        pending = {...grant}..remove('upload_url');
        journal.record('receipt:$createStep', pending);
        await _recheck();
        await _client.uploadV3PatchArtifact(
          grant['upload_url']! as String,
          journal.transport(arch).path,
        );
        journal.record(uploadStep, true);
      }
      final admitted = selectionV3Object(pending);
      verifyV3Receipt(registration, admitted, sameFields: fields);
      final id = admitted['artifact_id']! as String;
      final latest = await _recheck();
      final finalize = journal.request(
        finalizeStep,
        () => v3Mutation(latest),
      );
      await _receipt(
        journal,
        finalizeStep,
        finalize,
        () => _client.finalizeV3PatchArtifact(
          appId: appId,
          patchId: patchId,
          artifactId: id,
          body: finalize,
        ),
        sameFields: {'artifact_id': id, ...fields},
      );
    }
    final latest = await _recheck();
    final promotion = journal.request(
      'promote',
      () => {...v3Mutation(latest), 'action': 'promote'},
    );
    await _receipt(
      journal,
      'promote',
      promotion,
      () => _client.promoteV3Patch(
        appId: appId,
        releaseId: release.id,
        patchId: patchId,
        body: promotion,
      ),
      sameFields: {'patch_id': patchId, 'action': 'promote'},
    );
    for (final statement in statements) {
      final arch = statement['arch']! as String;
      final step = 'map:$arch';
      final expected = mappingRevisions[arch]!;
      final snapshot = await _recheck();
      final mapping = journal.request(
        step,
        () => {
          ...v3Mutation(snapshot),
          'expected_mapping_revision': expected,
          'platform': statement['platform'],
          'arch': arch,
          'channel': channel,
          'license_type': statement['license_type'],
          'target': {
            'kind': 'patch',
            'patch_number': statement['patch_number'],
            'artifact_hash': selectionV3Object(statement['artifact'])['sha256'],
            'encryption': statement['encryption'],
            'artifact_key_id': statement['artifact_key_id'],
          },
        },
      );
      final receipt = await _receipt(
        journal,
        step,
        mapping,
        () => _client.mapV3Patch(
          appId: appId,
          releaseId: release.id,
          variant: variant,
          body: mapping,
        ),
        sameFields: {
          'mapping_revision': '${BigInt.parse(expected) + BigInt.one}',
        },
      );
      logger.info(
        'Mapped $variant for ${statement['platform']}/$arch at revision ${receipt['mapping_revision']}.',
      );
    }
    return reservation;
  }

  Future<SelectionV3Json> _receipt(
    V3PublicationJournal journal,
    String step,
    SelectionV3Json body,
    Future<SelectionV3Json> Function() send, {
    Map<String, String> sameFields = const {},
  }) => journal.complete(
    step,
    send: () => _control(send),
    verify: (receipt) => verifyV3Receipt(body, receipt, sameFields: sameFields),
  );

  Future<SelectionV3Json> _control(
    Future<SelectionV3Json> Function() send,
  ) async {
    try {
      return await send();
    } on CodePushException catch (error) {
      if (error.statusCode != null) rethrow;
      // The same canonical body and UUID resume an uncertain transport result.
      await _recheck();
      return send();
    }
  }
}
