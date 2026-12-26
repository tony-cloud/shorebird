import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/commands/release/release_package_verify_command.dart';
import 'package:shorebird_cli/src/selection_v3/package_evidence.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:test/test.dart';

import '../helpers.dart';

void main() {
  useTempWorkingDirectory();
  late Directory caller;
  late Directory scratch;
  setUp(() {
    caller = Directory.systemTemp.createTempSync();
    scratch = Directory.systemTemp.createTempSync();
  });
  tearDown(() {
    caller.deleteSync(recursive: true);
    scratch.deleteSync(recursive: true);
  });

  test(
    'materializes the hash-approved ZIP after its caller path changed',
    () async {
      final source = File(p.join(caller.path, 'Runner.xcarchive.zip'));
      const entry = 'Products/Applications/Runner.app/Info.plist';
      List<int> archive(String contents) => ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.bytes(entry, utf8.encode(contents))),
      );
      final original = archive('approved');
      source.writeAsBytesSync(original);
      final blob = {
        'sha256': sha256.convert(original).toString(),
        'size': '${original.length}',
      };
      final snapshot = await snapshotV3ApprovedArchive(source, blob, scratch);

      source.writeAsBytesSync(archive('replaced'));
      final inspection = v3PrimaryInspection(
        snapshot!,
        ReleasePlatform.ios,
        scratch,
      );

      expect(snapshot.readAsBytesSync(), original);
      expect(
        File(p.join(inspection.package.path, entry)).readAsStringSync(),
        'approved',
      );
      expect(inspection.stage, 'build');
      await expectLater(
        snapshotV3ApprovedArchive(source, blob, scratch),
        throwsA(isA<SelectionV3Exception>()),
      );
    },
  );

  test('snapshots supplement bytes once and rejects a trailing byte', () async {
    const original = <int>[1, 2, 3];
    final source = File(p.join(caller.path, 'supplement.zip'))
      ..writeAsBytesSync(original);
    final blob = {'sha256': sha256.convert(original).toString(), 'size': '3'};
    final snapshot = await snapshotV3ApprovedArchive(source, blob, scratch);
    source.writeAsBytesSync([...original, 4]);
    expect(snapshot!.readAsBytesSync(), original);
    await expectLater(
      snapshotV3ApprovedArchive(source, blob, scratch),
      throwsA(isA<SelectionV3Exception>()),
    );
  });
}
