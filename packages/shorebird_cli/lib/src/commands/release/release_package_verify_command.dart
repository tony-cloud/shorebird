import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';

/// Verifies exact package evidence locally for an offline authority issuer.
class ReleasePackageVerifyCommand extends ShorebirdCommand {
  ReleasePackageVerifyCommand() {
    argParser
      ..addOption('request-dir', mandatory: true)
      ..addOption('scope', mandatory: true)
      ..addOption('primary', mandatory: true)
      ..addOption('supplement');
  }

  @override
  String get name => 'release-package-verify';

  @override
  bool get reservesStdout => true;

  @override
  String get description =>
      'Verify finished release evidence for offline approval.';

  @override
  Future<int> run() async {
    if (isJsonMode) {
      usageException(
        'release-package-verify writes verified YAML. Remove --json.',
      );
    }
    final producer = V3Producer.load();
    configureV3Finalization(producer.toolchain);
    final work = Directory(results['request-dir'] as String);
    SelectionV3Json read(File file) => selectionV3Object(
      decodeSelectionV3Json(readV3File(file, selectionV3ControlBytes)),
    );
    final issuance = read(File('${work.path}/request.json'));
    final hosts = read(File('${work.path}/final-hosts.json'));
    final scope = read(File(results['scope'] as String));
    requireV3(
      scope.length == 2 &&
          scope.containsKey('release') &&
          scope.containsKey('target'),
      'malformed',
      'expected a closed release/target scope',
    );
    final release = validateSelectionV3Body('release', scope['release']);
    final target = validateSelectionV3Body('target', scope['target']);
    final appId = release['app_id']! as String;
    final version = release['release_version']! as String;
    requireV3(
      selectionV3JsonDigest(release) ==
              selectionV3JsonDigest(producer.release(appId, version)) &&
          selectionV3JsonDigest(release) ==
              selectionV3JsonDigest(issuance['release']),
      'scope_mismatch',
      'package approval differs from the offline producer',
    );
    final targetId = selectionV3TargetId(release, target);
    final platform = ReleasePlatform.values.singleWhere(
      (item) => item.name == target['platform'],
    );
    final arch = target['arch']! as String;
    final primaryInput = File(results['primary'] as String);
    final supplementPath = results['supplement'] as String?;
    final supplementInput = supplementPath == null
        ? null
        : File(supplementPath);

    final related = selectionV3Objects(issuance['targets'])
        .where(
          (value) =>
              value['platform'] == platform.name &&
              selectionV3JsonDigest(value['primary']) ==
                  selectionV3JsonDigest(target['primary']),
        )
        .toList();
    requireV3(
      related.any((value) => selectionV3TargetId(release, value) == targetId),
      'scope_mismatch',
      'exact target missing from offline request',
    );
    final packageArches =
        related.map((item) => item['arch']! as String).toList()..sort();
    final digest = target['manifest_sha256']! as String;
    final scratch = Directory.systemTemp.createTempSync(
      'shorebird-offline-package-',
    );
    try {
      final primary = (await snapshotV3ApprovedArchive(
        primaryInput,
        target['primary'],
        scratch,
      ))!;
      final supplement = await snapshotV3ApprovedArchive(
        supplementInput,
        target['supplement'],
        scratch,
      );
      final inspection = v3PrimaryInspection(primary, platform, scratch);
      await artifactBuilder.verifyHardenedArtifact(
        artifactPath: inspection.package.path,
        stage: inspection.stage,
        platform: platform.name,
        recordManifests: [digest],
        targetArches: packageArches,
      );
      final measured = [
        for (final item in related)
          await measureV3Package(
            producer: producer,
            release: release,
            platform: platform,
            arch: item['arch']! as String,
            packageArches: packageArches,
            primary: primary,
            inspectedPackage: inspection.package,
            supplement: supplement,
            nativeLimit: null,
            enforceNativeLimit: false,
            expectedDigest: item['manifest_sha256']! as String,
            publication: true,
          ),
      ];
      for (final item in measured) {
        final expected = related.singleWhere(
          (value) => value['arch'] == item.scope.arch,
        );
        requireV3(
          selectionV3TargetScopeFields.every(
            (key) => item.scope.toJson()[key] == expected[key],
          ),
          'scope_mismatch',
          'packaged release scope differs from offline request',
        );
      }

      final path = hosts['${platform.name}/$arch'] ?? hosts[platform.name];
      if (path is! String) {
        throw const SelectionV3Exception(
          'scope_mismatch',
          'finished host file is required',
        );
      }
      final current = measured.singleWhere((item) => item.scope.arch == arch);
      await verifyV3FinishedHost(
        path: path,
        platform: platform,
        scopes: [
          for (final item in measured)
            if ((hosts['${platform.name}/${item.scope.arch}'] ??
                    hosts[platform.name]) ==
                path)
              item.scope,
        ],
        manifestDigest: current.manifest.digest,
        yaml: current.yaml,
        component: inspection.stage == 'component',
        aotLinkBase: current.aotLinkBase,
      );
      stdout.add(current.yaml);
      await stdout.flush();
      return ExitCode.success.code;
    } finally {
      scratch.deleteSync(recursive: true);
    }
  }
}

/// Copies one caller input into private scratch and verifies the exact bytes
/// the offline package inspectors will read. The filename retains its layout
/// suffix, including the archive type for Apple ZIPs.
Future<File?> snapshotV3ApprovedArchive(
  File? source,
  Object? expected,
  Directory scratch,
) async {
  if (source == null && expected == null) return null;
  requireV3(
    source != null &&
        expected != null &&
        FileSystemEntity.isFileSync(source.path),
    'scope_mismatch',
    'package association mismatch',
  );
  final blob = selectionV3Object(expected);
  validateSelectionV3Blob(blob, selectionV3PackageBytes);
  final size = int.parse(blob['size']! as String);
  final directory = scratch.createTempSync('original-');
  final snapshot = File(p.join(directory.path, p.basename(source!.path)));
  final output = snapshot.openWrite();
  try {
    // Read one extra byte so a trailing modification cannot pass the size check.
    await output.addStream(source.openRead(0, size + 1));
    await output.flush();
  } finally {
    await output.close();
  }
  requireV3(
    await snapshot.length() == size &&
        (await sha256.bind(snapshot.openRead()).first).toString() ==
            blob['sha256'],
    'scope_mismatch',
    'package input differs from its exact approved bytes',
  );
  return snapshot;
}
