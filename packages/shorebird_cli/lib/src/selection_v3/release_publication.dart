import 'dart:io';

import 'package:meta/meta.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_cli/src/selection_v3/publication_journal.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart'
    show ReleaseStatus;
import 'package:uuid/uuid.dart';

/// All uses of a v3 mutation check the committed snapshot and request ID.
void verifyV3Receipt(
  SelectionV3Json body,
  SelectionV3Json receipt, {
  Map<String, String> sameFields = const {},
}) {
  requireV3(
    receipt['generation'] == body['expected_generation'] &&
        receipt['delegation_sha256'] == body['expected_delegation_sha256'] &&
        receipt['request_id'] == body['request_id'] &&
        sameFields.entries.every((entry) => receipt[entry.key] == entry.value),
    'authority_conflict',
    'service receipt differs from the requested authorization',
  );
}

/// Origin-independent activation and patch CAS body fields.
SelectionV3Json v3Mutation(SelectionV3Authority authority) => {
  'version': 3,
  ...authority.preconditions,
  'request_id': const Uuid().v4(),
};

/// Prepared runnable target admission. Package measurements construct the
/// authority vector only after signing and deployment checks have completed.
final class V3ReleasePublication {
  V3ReleasePublication({
    required this.appId,
    required this.release,
    required this.platform,
    required this.arches,
    required this.hosts,
    required this.nativeLimit,
    this.patchGroups = const [],
    this.workDirectory,
    this.envelopeFile,
  });

  final String appId;
  final Release release;
  final ReleasePlatform platform;
  final List<String> arches;
  final Map<String, String> hosts;
  final int? nativeLimit;

  /// Group names to attach atomically when activating the release.
  final List<String> patchGroups;
  final Directory? workDirectory;
  final File? envelopeFile;
  CodePushClient get _client => codePushClientWrapper.codePushClient;

  /// Verifies the real finished host and admits every requested architecture.
  /// Returns false when the exact request was saved for offline approval.
  Future<bool> registerAndActivate() async {
    V3Producer.checkRevision(release);
    final producer = V3Producer.load();
    final identity = producer.release(appId, release.version);
    final directory = Directory.systemTemp.createTempSync(
      'shorebird-admission-',
    );
    try {
      final artifacts = await _client.getReleaseArtifacts(
        appId: appId,
        releaseId: release.id,
        platform: platform,
      );
      final packages = V3PackageSet(
        producer: producer,
        release: identity,
        artifacts: artifacts,
        platform: platform,
        directory: directory,
        nativeLimit: nativeLimit,
      );
      final evidence = await packages.measure(arches, publication: true);
      requireV3(
        evidence.every(
          (item) =>
              item.aotLinkBase == null || item.primary.releaseId == release.id,
        ),
        'scope_mismatch',
        'the linked iOS archive belongs to another release',
      );
      for (final id in evidence.map((item) => item.primary.id).toSet()) {
        final local = evidence.where((item) => item.primary.id == id).toList();
        final inspection = packages.inspection(local.first.primary);
        await artifactBuilder.verifyHardenedArtifact(
          artifactPath: inspection.package.path,
          stage: inspection.stage,
          platform: platform.name,
          recordManifests: local
              .map((item) => item.manifest.digest)
              .toSet()
              .toList(),
          targetArches: local.map((item) => item.scope.arch).toList()..sort(),
        );
      }
      await _verifyFinalHosts(evidence);
      final targets = {
        for (final entry in evidence)
          selectionV3TargetId(identity, entry.target): entry,
      };
      final current = await _client.getUpdateAuthority(
        appId: appId,
        releaseId: release.id,
      );
      final prior = current == null
          ? null
          : producer.verifyAuthority(
              current,
              identity,
              live: false,
              observeProducer: false,
            );
      if (prior != null)
        verifySelectionV3Associations(prior, current!['targets']);
      final previousPlatform =
          prior?.targets.entries
              .where(
                (entry) => entry.value['platform'] == platform.name,
              )
              .map((entry) => entry.key)
              .toSet() ??
          const <String>{};
      if (previousPlatform.isNotEmpty) {
        requireV3(
          previousPlatform.length == targets.length &&
              previousPlatform.containsAll(targets.keys),
          'scope_mismatch',
          'draft platform already has a different immutable target set',
        );
        final associations = verifySelectionV3Associations(
          prior!,
          current!['targets'],
        );
        for (final entry in targets.entries) {
          final association = entry.value.association(entry.key)
            ..remove('compiled_yaml');
          requireV3(
            selectionV3JsonDigest(associations[entry.key]) ==
                selectionV3JsonDigest(association),
            'scope_mismatch',
            'stored target associations changed',
          );
          prior.checkObserved(entry.value.manifest.trust);
          requireV3(
            !prior.revoked.contains(entry.value.manifest.signer),
            'signer_revoked',
            'build signer revoked',
          );
        }
        prior
          ..checkObserved(producer.trust)
          ..checkCurrent(v3Now);
        if (release.platforms[platform]?.status != ReleaseStatus.active) {
          await _activate(prior, producer, identity, associations);
        } else {
          _requireAttachedGroups(release);
        }
        return true;
      }

      requireV3(
        release.platforms[platform]?.status != ReleaseStatus.active,
        'authority_conflict',
        'an active platform is missing its immutable target associations',
      );
      final authorities =
          <SelectionV3Json>[
            ...?prior?.targets.values,
            for (final item in targets.values) item.target,
          ]..sort(
            (a, b) => "${a['platform']}/${a['arch']}".compareTo(
              "${b['platform']}/${b['arch']}",
            ),
          );
      final issuer = v3Command(v3IssuerVariable);
      final work = workDirectory ?? directory;
      requireV3(
        issuer != null || envelopeFile != null || workDirectory != null,
        'signer_role',
        'configure $v3IssuerVariable or use --authority-work-dir to prepare offline approval',
      );
      work.createSync(recursive: true);
      final requestFile = File('${work.path}/request.json');
      final config = _rolePolicy();
      final previousRequest = requestFile.existsSync()
          ? _readJson(requestFile)
          : null;
      final requested = {
        'release': identity,
        'issued_at': previousRequest?['issued_at'] ?? '$v3Now',
        'expires_at': config['expires_at'],
        'targets': authorities,
        'roles': config['roles'],
        'revoked_key_ids': config['revoked_key_ids'],
      };
      if (previousRequest != null) {
        requireV3(
          selectionV3JsonDigest(previousRequest) ==
              selectionV3JsonDigest(requested),
          'authority_conflict',
          'prepared approval request differs from the measured release',
        );
      }
      _writeJson(requestFile, requested);
      _writeJson(File('${work.path}/trust.json'), producer.trust.bundle);
      _writeJson(File('${work.path}/prior.json'), current);
      _writeJson(
        File('${work.path}/preconditions.json'),
        prior?.preconditions ??
            {
              'expected_generation': '0',
              'expected_delegation_sha256': null,
            },
      );
      final storedFiles = <String, SelectionV3Json>{};
      for (final entry in targets.entries) {
        final item = entry.value;
        storedFiles[entry.key] = {
          'primary': _export(packages.file(item.primary), work, directory),
          'supplement': item.supplement == null
              ? null
              : _export(packages.file(item.supplement!), work, directory),
        };
      }
      _writeJson(File('${work.path}/evidence.json'), storedFiles);
      _writeJson(File('${work.path}/final-hosts.json'), hosts);
      final Object? envelope;
      if (envelopeFile != null) {
        envelope = _readJson(envelopeFile!);
      } else if (issuer != null) {
        envelope = decodeSelectionV3Json(
          await runV3Signer(
            issuer,
            ['--request-dir', work.absolute.path],
            maximum: selectionV3ControlBytes,
          ),
        );
      } else {
        logger.info('Prepared update authority approval in ${work.path}.');
        return false;
      }
      final authority = verifySelectionV3Authority(
        trust: producer.trust.bundle,
        delegation: envelope,
        pin: producer.pin,
        now: v3Now,
        minimum: producer.toolchain.minDelegationsVersion,
        expectedRelease: identity,
        previous: prior,
        observed: [
          producer.trust,
          for (final item in evidence) item.manifest.trust,
        ],
      );
      final approval = authority.signed.payload;
      for (final field in [
        'release',
        'issued_at',
        'expires_at',
        'targets',
        'roles',
      ]) {
        requireV3(
          selectionV3JsonDigest(approval[field]) ==
              selectionV3JsonDigest(requested[field]),
          'authority_conflict',
          'offline approval differs from the requested $field',
        );
      }
      requireV3(
        approval['generation'] ==
                '${int.parse(prior?.generation ?? '0') + 1}' &&
            authority.revoked.containsAll(
              (config['revoked_key_ids']! as List<Object?>).cast<String>(),
            ) &&
            evidence.every(
              (item) => !authority.revoked.contains(item.manifest.signer),
            ),
        'authority_conflict',
        'offline approval generation or revocation mismatch',
      );
      final response = await _client.putUpdateAuthority(
        appId: appId,
        releaseId: release.id,
        body: {
          'expected_generation': prior?.generation ?? '0',
          'expected_delegation_sha256': prior?.digest,
          'trust': producer.trust.bundle,
          'delegation': envelope,
          'packages': [
            for (final entry in targets.entries)
              entry.value.association(entry.key),
          ],
        },
      );
      final committed = producer.verifyAuthority(
        response,
        identity,
        previous: authority,
      );
      requireV3(
        committed.digest == authority.digest,
        'authority_conflict',
        'registered authority digest differs',
      );
      final associations = verifySelectionV3Associations(
        committed,
        response['targets'],
      );
      for (final entry in targets.entries) {
        final expected = entry.value.association(entry.key)
          ..remove('compiled_yaml');
        requireV3(
          selectionV3JsonDigest(expected) ==
              selectionV3JsonDigest(associations[entry.key]),
          'scope_mismatch',
          'registered package association differs',
        );
      }
      await _activate(committed, producer, identity, associations);
      return true;
    } finally {
      directory.deleteSync(recursive: true);
    }
  }

  Future<void> _verifyFinalHosts(List<V3PackageEvidence> evidence) async {
    final byHost = <String, List<V3PackageEvidence>>{};
    for (final item in evidence) {
      final path =
          hosts['${platform.name}/${item.scope.arch}'] ?? hosts[platform.name];
      requireV3(
        path != null,
        'scope_mismatch',
        'set --final-host for each requested architecture',
      );
      (byHost[path!] ??= []).add(item);
    }
    for (final MapEntry(key: path, value: items) in byHost.entries) {
      final sameDigest = items.map((item) => item.manifest.digest).toSet();
      requireV3(
        sameDigest.length == 1,
        'scope_mismatch',
        'one final host has differing P3 manifests',
      );
      final first = items.first;
      requireV3(
        items.every(
          (item) =>
              selectionV3Digest(item.yaml) == selectionV3Digest(first.yaml),
        ),
        'scope_mismatch',
        'one final host has differing P3 YAML bytes',
      );
      await verifyV3FinishedHost(
        path: path,
        platform: platform,
        scopes: items.map((item) => item.scope).toList(),
        manifestDigest: sameDigest.single,
        yaml: first.yaml,
        component: const {'aar', 'xcframework'}.contains(first.primary.arch),
        aotLinkBase: first.aotLinkBase,
      );
    }
  }

  void _requireAttachedGroups(Release active) {
    requireV3(
      patchGroups.every(active.patchGroups.contains),
      'scope_mismatch',
      'active release is missing requested patch groups. '
          'Use shorebird patch-groups add to update its membership.',
    );
  }

  Future<void> _activate(
    SelectionV3Authority authority,
    V3Producer producer,
    SelectionV3Json identity,
    Map<String, SelectionV3Json> associations,
  ) async {
    authority.checkCurrent(v3Now);
    final sorted = [...arches]..sort();
    final work = workDirectory;
    final journal = work == null
        ? null
        : V3PublicationJournal.open(
            Directory('${work.path}/.activation-${platform.name}'),
            {
              'operation': 'activate',
              'release': identity,
              'release_id': '${release.id}',
              'authority_sha256': authority.digest,
              'arch': sorted,
              if (patchGroups.isNotEmpty) 'patch_groups': patchGroups,
              'associations': associations,
            },
            apiBase: _client.apiBaseUri,
          );
    SelectionV3Json build() => {
      ...v3Mutation(authority),
      'platform': platform.name,
      'status': 'active',
      'arches': sorted,
      if (patchGroups.isNotEmpty) 'patch_groups': patchGroups,
    };
    try {
      var replayed = journal?.read('request:activate') != null;
      final body = journal?.request('activate', build) ?? build();
      requireV3(
        selectionV3JsonDigest(body['patch_groups']) ==
            selectionV3JsonDigest(patchGroups.isEmpty ? null : patchGroups),
        'publication_state',
        'saved activation request has different patch groups',
      );
      Future<SelectionV3Json> activate() => _client.activateV3Release(
        appId: appId,
        releaseId: release.id,
        body: body,
      );
      SelectionV3Json response;
      try {
        response = await activate();
      } on CodePushException catch (error) {
        if (error.statusCode != null && error.statusCode != 409) rethrow;
        final latest = await codePushClientWrapper.getRelease(
          appId: appId,
          releaseVersion: release.version,
        );
        final current = await _client.getUpdateAuthority(
          appId: appId,
          releaseId: release.id,
        );
        requireV3(
          latest.id == release.id &&
              latest.flutterRevision == release.flutterRevision &&
              latest.selectionProtocol == 3 &&
              current != null,
          'authority_conflict',
          'release changed during activation',
        );
        final verified = producer.verifyAuthority(
          current!,
          identity,
          previous: authority,
        );
        requireV3(
          verified.digest == authority.digest &&
              selectionV3JsonDigest(
                    verifySelectionV3Associations(verified, current['targets']),
                  ) ==
                  selectionV3JsonDigest(associations),
          'authority_conflict',
          'activation could not be reconciled to the verified authority',
        );
        if (latest.platforms[platform]?.status == ReleaseStatus.active) {
          _requireAttachedGroups(latest);
          return;
        }
        if (error.statusCode != null) rethrow;
        replayed = true;
        response = await activate();
      }
      await confirmActivation(body, response, replayed: replayed);
      journal?.record('receipt:activate', response);
    } finally {
      journal?.close();
    }
  }

  /// A replayed receipt describes the original transaction. A later request
  /// may have deactivated the platform or removed a group under the same
  /// authority, so recovery must also check the current release.
  @visibleForTesting
  Future<void> confirmActivation(
    SelectionV3Json body,
    SelectionV3Json response, {
    required bool replayed,
  }) async {
    verifyV3Receipt(
      body,
      response,
      sameFields: {'platform': platform.name, 'status': 'active'},
    );
    requireV3(
      selectionV3JsonDigest([...arches]..sort()) ==
          selectionV3JsonDigest(response['arches']),
      'scope_mismatch',
      'activation receipt has a different architecture set',
    );
    if (!replayed) return;
    final latest = await codePushClientWrapper.getRelease(
      appId: appId,
      releaseVersion: release.version,
    );
    requireV3(
      latest.id == release.id &&
          latest.appId == appId &&
          latest.version == release.version &&
          latest.flutterRevision == release.flutterRevision &&
          latest.selectionProtocol == 3 &&
          latest.platforms[platform]?.status == ReleaseStatus.active,
      'authority_conflict',
      'saved activation no longer matches the active release. '
          'Use a new --authority-work-dir to reactivate it.',
    );
    _requireAttachedGroups(latest);
  }
}

SelectionV3Json _rolePolicy() {
  final path = platform.environment[v3PolicyVariable];
  requireV3(
    path != null && path.isNotEmpty,
    'signer_role',
    'configure $v3PolicyVariable',
  );
  final json = _readJson(File(path!));
  requireV3(
    json.keys.toSet().length == 3 &&
        json.containsKey('roles') &&
        json['revoked_key_ids'] is List<Object?> &&
        json['expires_at'] is String,
    'malformed',
    'invalid offline update-role policy',
  );
  return json;
}

SelectionV3Json _readJson(File file) {
  final value = decodeSelectionV3Json(
    readV3File(file, selectionV3ControlBytes),
  );
  if (value is! SelectionV3Json) {
    throw const SelectionV3Exception(
      'malformed',
      'expected a publication JSON object',
    );
  }
  return value;
}

void _writeJson(File file, Object? value) =>
    file.writeAsStringSync(encodeSelectionV3Json(value), flush: true);

String _export(File file, Directory work, Directory temporary) =>
    work.path == temporary.path
    ? file.absolute.path
    : file.copySync('${work.path}/${file.uri.pathSegments.last}').absolute.path;

/// Parses explicit host paths without interpreting any part as shell syntax.
Map<String, String> parseV3Hosts(Iterable<String> values) {
  final hosts = <String, String>{};
  for (final value in values) {
    final split = value.indexOf('=');
    requireV3(
      split > 0 && split < value.length - 1,
      'malformed',
      'expected --final-host=PLATFORM[/ARCH]=PATH',
    );
    final name = value.substring(0, split);
    requireV3(
      !hosts.containsKey(name),
      'malformed',
      'duplicate final-host target',
    );
    hosts[name] = File(value.substring(split + 1)).absolute.path;
  }
  return hosts;
}

/// Uses the selected local producer when finalizing an earlier staged build.
void configureV3Finalization(ToolchainSecurity toolchain) {
  artifactBuilder.securityBuildEnvironment = {
    ...toolchain.buildEnvironment,
    securityDevelopmentExceptionsEnvironmentVariable: 'false',
    v3ProtocolVariable: '3',
  };
  if (toolchain.profile == SecurityProfile.hardenedDiversified) {
    artifactBuilder.bytecodeProfile = BytecodeProfile.forToolchain(
      platform.environment,
      toolchain,
    );
  }
}

/// Compares publisher evidence with the verifier’s authenticated host snapshot.
Future<void> verifyV3FinishedHost({
  required String path,
  required ReleasePlatform platform,
  required List<ReleaseSelectionScope> scopes,
  required String manifestDigest,
  required List<int> yaml,
  bool component = false,
  File? aotLinkBase,
}) async {
  if (scopes.any((scope) => scope.runtimeProfile == 'ios-aot-link')) {
    requireV3(
      !component &&
          platform == ReleasePlatform.ios &&
          path.endsWith('.ipa') &&
          scopes.length == 1 &&
          aotLinkBase != null &&
          aotLinkBase.existsSync(),
      'scope_mismatch',
      'linked iOS deployment requires the signed IPA and original App.link',
    );
  }
  requireV3(
    !component ||
        switch (platform) {
          ReleasePlatform.android => path.endsWith('.apk'),
          ReleasePlatform.ios => path.endsWith('.ipa'),
          _ => false,
        },
    'scope_mismatch',
    'a staged component needs its signed consuming APK or IPA',
  );
  final expected = {for (final scope in scopes) scope.arch: scope};
  requireV3(
    expected.isNotEmpty && expected.length == scopes.length,
    'scope_mismatch',
    'invalid final-host architecture set',
  );
  final report = await artifactBuilder.verifyHardenedArtifact(
    artifactPath: path,
    platform: platform.name,
    recordManifests: [manifestDigest],
    stage: 'final-host',
    aotLinkBase: aotLinkBase?.absolute.path,
    targetArches: expected.keys.toList()..sort(),
  );
  final measured = report['publication_targets'];
  requireV3(
    measured is List<Object?> && measured.length == expected.length,
    'scope_mismatch',
    'verifier did not report the complete final-host target set',
  );
  final expectedYaml = selectionV3Digest(yaml);
  for (final record in measured as List<Object?>) {
    if (record is! SelectionV3Json || record['scope'] is! SelectionV3Json) {
      throw const SelectionV3Exception(
        'scope_mismatch',
        'verifier returned malformed final-host target evidence',
      );
    }
    final scope = record['scope']! as SelectionV3Json;
    final target = expected.remove(scope['arch']);
    requireV3(
      record.length == 4 &&
          record['manifest_sha256'] == manifestDigest &&
          record['compiled_yaml_sha256'] == expectedYaml &&
          target != null &&
          record['baseline_sha256'] == target.baseArtifactHash &&
          selectionV3JsonDigest(scope) ==
              selectionV3JsonDigest(target.toJson()),
      'scope_mismatch',
      'verified final-host package differs from the original approved target',
    );
  }
}
