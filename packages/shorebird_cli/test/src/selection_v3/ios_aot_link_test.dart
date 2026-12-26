import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:mocktail/mocktail.dart';
import 'package:open_aot_patch_tools/open_aot_patch_tools.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/archive_analysis/release_selection_archive.dart';
import 'package:shorebird_cli/src/artifact_builder/artifact_builder.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/executables/ios_linker.dart';
import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';

import '../helpers.dart';
import '../mocks.dart';

void main() {
  useTempWorkingDirectory();
  const app = '11111111-1111-4111-8111-111111111111';
  const version = '1.0.0+1';
  const sidecar =
      '#osb-link-info 2\n'
      'id\tsnapshot_hash\taaaa\n'
      'id\tfeatures\tproduct arm64 ios\n'
      'meta\ttext_image_size\t4\n';
  final textDigest = sha256.convert(utf8.encode('text')).toString();
  final scope = ReleaseSelectionScope(
    appId: app,
    releaseVersion: version,
    platform: 'ios',
    arch: 'aarch64',
    baseArtifactHash: sha256.convert(utf8.encode('datatext')).toString(),
    hostAbiHash: null,
    runtimeProfile: runtimeModeIosAotLink,
    selectionProtocol: 3,
  );

  late Directory scratch;
  late Directory archive;
  late Directory original;
  late File binary;
  late MockIosLinker linker;
  late String measuredBase;

  setUp(() {
    scratch = createSystemTemp();
    archive = Directory(p.join(scratch.path, 'release.xcarchive'));
    final framework = Directory(
      p.join(
        archive.path,
        'Products/Applications/App.app/Frameworks/App.framework',
      ),
    )..createSync(recursive: true);
    binary = File(p.join(framework.path, 'App'))..writeAsStringSync('macho');
    final assets = Directory(p.join(framework.path, 'flutter_assets'))
      ..createSync();
    File(p.join(assets.path, 'shorebird.yaml')).writeAsStringSync(
      'selection_protocol: 3\naot_patch_runtime_mode: ios-aot-link\n',
    );
    File(
      p.join(assets.path, 'shorebird_release_scope_ios_aarch64.json'),
    ).writeAsStringSync(jsonEncode(scope.toJson()));

    original = scratch.createTempSync('supplement');
    File(p.join(original.path, 'App.link')).writeAsStringSync(sidecar);
    File(p.join(original.path, 'app.dill')).writeAsStringSync('kernel');
    binary.copySync(p.join(original.path, 'App.macho'));
    AotLinkSupplement.write(
      original,
      releaseTextSha256: textDigest,
      textImageSize: 4,
    );
    AotLinkSupplement.stamp(original, releaseId: 42, appBuildId: version);
    linker = MockIosLinker();
    measuredBase = 'datatext';
    when(linker.prepareManaged).thenAnswer((_) async {});
    when(
      () => linker.info(
        base: binary.path,
        baseLink: any(named: 'baseLink'),
      ),
    ).thenAnswer(
      (_) async => IosSnapshotInfo(
        format: 'macho',
        textSize: 4,
        textSha256: textDigest,
      ),
    );
    when(
      () => linker.diffBase(
        base: binary.path,
        baseLink: any(named: 'baseLink'),
        out: any(named: 'out'),
      ),
    ).thenAnswer((call) async {
      File(call.namedArguments[#out] as String).writeAsStringSync(measuredBase);
    });
  });

  Future<File> measure({int releaseId = 42, int protocol = 3}) async {
    File? packagedBinary;
    final admitted = ReleaseSelectionArchive.verifyPackage(
      archive,
      appId: app,
      version: version,
      platform: 'ios',
      protocol: protocol,
      onAotLinkBinary: (file) => packagedBinary = file,
    );
    final files = Archive();
    for (final file in original.listSync().whereType<File>()) {
      files.addFile(
        ArchiveFile(
          p.basename(file.path),
          file.lengthSync(),
          file.readAsBytesSync(),
        ),
      );
    }
    final supplement = File(p.join(scratch.path, 'supplement.zip'))
      ..writeAsBytesSync(ZipEncoder().encode(files));
    return runScoped(
      () => verifyV3AotLinkBaseline(
        binary: packagedBinary!,
        supplement: supplement,
        scope: admitted,
        scratch: scratch,
        releaseId: releaseId,
      ),
      values: {
        artifactManagerRef.overrideWith(ArtifactManager.new),
        iosLinkerRef.overrideWith(() => linker),
      },
    );
  }

  test(
    'matches original data and text, then verifies the signed IPA',
    () async {
      final base = await measure();
      expect(base.readAsStringSync(), sidecar);
      verify(linker.prepareManaged).called(1);
      final builder = MockArtifactBuilder();
      final manifest = 'f' * 64;
      final yaml = utf8.encode('signed policy');
      when(
        () => builder.verifyHardenedArtifact(
          artifactPath: 'App.ipa',
          platform: 'ios',
          stage: 'final-host',
          targetArches: ['aarch64'],
          recordManifests: [manifest],
          aotLinkBase: base.absolute.path,
        ),
      ).thenAnswer(
        (_) async => {
          'publication_targets': [
            {
              'scope': scope.toJson(),
              'manifest_sha256': manifest,
              'compiled_yaml_sha256': selectionV3Digest(yaml),
              'baseline_sha256': scope.baseArtifactHash,
            },
          ],
        },
      );
      Future<void> verifyHost(String path, File? link) => runScoped(
        () => verifyV3FinishedHost(
          path: path,
          platform: ReleasePlatform.ios,
          scopes: [scope],
          manifestDigest: manifest,
          yaml: yaml,
          aotLinkBase: link,
        ),
        values: {artifactBuilderRef.overrideWith(() => builder)},
      );
      await verifyHost('App.ipa', base);
      await expectLater(verifyHost('App.ipa', null), throwsFormatException);
      await expectLater(
        verifyHost('App.xcarchive', base),
        throwsFormatException,
      );
    },
  );

  test('rejects a linked scope under protocol 2', () async {
    await expectLater(measure(protocol: 2), throwsFormatException);
    verifyZeroInteractions(linker);
  });

  test('rejects other data even if release text still matches', () async {
    measuredBase = 'othertext';
    await expectLater(measure(), throwsA(isA<SelectionV3Exception>()));
  });

  test('rejects a supplement stamped for another release', () async {
    await expectLater(measure(releaseId: 41), throwsFormatException);
    verifyZeroInteractions(linker);
  });

  test('rejects a supplement with a conflicting runtime mode', () async {
    final manifest = File(
      p.join(original.path, AotLinkSupplement.manifestFileName),
    );
    final metadata =
        jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>;
    metadata['runtime_mode'] = 'native-aot';
    manifest.writeAsStringSync(jsonEncode(metadata));
    await expectLater(measure(), throwsFormatException);
    verifyZeroInteractions(linker);
  });

  test('requires App.link in the verified supplement', () async {
    File(p.join(original.path, 'App.link')).deleteSync();
    await expectLater(measure(), throwsA(isA<AotLinkSupplementException>()));
    verifyZeroInteractions(linker);
  });

  test('rejects substitution of the archived App before linking', () async {
    binary.writeAsStringSync('another App');
    await expectLater(measure(), throwsFormatException);
    verifyZeroInteractions(linker);
  });
}
