import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/selection_v3/apple_package.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

import '../helpers.dart';

void main() {
  useTempWorkingDirectory();
  late Directory temporary;

  setUp(() => temporary = Directory.systemTemp.createTempSync());
  tearDown(() => temporary.deleteSync(recursive: true));

  File zip(String name, Iterable<ArchiveFile> members) {
    final archive = Archive();
    for (final member in members) {
      archive.addFile(member);
    }
    final encoded = Uint8List.fromList(ZipEncoder().encode(archive));
    final fields = ByteData.sublistView(encoded);
    // The Dart encoder stores the UNIX mode but marks the creator as DOS.
    var next = fields.getUint32(encoded.length - 6, Endian.little);
    for (var index = 0; index < archive.files.length; index++) {
      encoded[next + 5] = 3;
      next +=
          46 +
          fields.getUint16(next + 28, Endian.little) +
          fields.getUint16(next + 30, Endian.little) +
          fields.getUint16(next + 32, Endian.little);
    }
    return File(p.join(temporary.path, name))..writeAsBytesSync(encoded);
  }

  ArchiveFile bytes(String name, String content) =>
      ArchiveFile.bytes(name, utf8.encode(content));
  ArchiveFile link(String name, String relativeTarget) =>
      bytes(name, relativeTarget)..mode = 0xa1ff;

  test(
    'materializes the Apple archive layout and preserves framework links',
    () {
      const framework = 'Foo.app/Contents/Frameworks/FlutterMacOS.framework';
      final source = zip('original.app.zip', [
        bytes('$framework/Versions/A/FlutterMacOS', 'engine'),
        bytes('$framework/Versions/A/Resources/info', 'resources'),
        link('$framework/Versions/Current', 'A'),
        link('$framework/FlutterMacOS', 'Versions/Current/FlutterMacOS'),
        link('$framework/Resources', 'Versions/Current/Resources'),
        bytes('Foo.app/Contents/Info.plist', 'plist'),
      ]);
      final original = source.readAsBytesSync();

      final package = materializeV3ApplePackage(source, temporary);
      final installed = p.join(
        package.path,
        'Contents',
        'Frameworks',
        'FlutterMacOS.framework',
      );
      expect(package.path, endsWith('.app'));
      expect(Link(p.join(installed, 'Versions', 'Current')).targetSync(), 'A');
      expect(
        File(p.join(installed, 'FlutterMacOS')).readAsStringSync(),
        'engine',
      );
      expect(
        File(p.join(installed, 'Resources', 'info')).readAsStringSync(),
        'resources',
      );
      expect(source.readAsBytesSync(), original);
    },
    skip: Platform.isWindows
        ? 'framework symlinks require macOS or Unix'
        : false,
  );

  test('assigns the genuine Xcode inspection layout to a flat ZIP', () {
    final source = zip('42.xcarchive.zip', [
      bytes('Products/Applications/Runner.app/Info.plist', 'plist'),
    ]);
    final package = materializeV3ApplePackage(source, temporary);
    expect(package.path, endsWith('.xcarchive'));
    expect(
      File(
        p.join(
          package.path,
          'Products',
          'Applications',
          'Runner.app',
          'Info.plist',
        ),
      ).existsSync(),
      isTrue,
    );
  });

  test('uses the component name expected by the device-only verifier', () {
    final source = zip('42.xcframework.zip', [
      bytes('ios-arm64/App.framework/Info.plist', 'plist'),
    ]);
    final package = materializeV3ApplePackage(source, temporary);
    expect(p.basename(package.path), 'App.xcframework');
  });

  for (final (label, added) in [
    ('entry outside the root', [bytes('../outside', 'bad')]),
    ('case aliases', [bytes('contents/Info.plist', 'alias')]),
    ('escaping link', [link('Contents/escape', '../../outside')]),
    ('closed link cycle', [link('Contents/loop', 'loop')]),
    (
      'children below links',
      [
        link('Contents/alias', 'Info.plist'),
        bytes('Contents/alias/file', 'bad'),
      ],
    ),
  ]) {
    test('rejects $label without leaving an extracted tree', () {
      final source = zip('original.app.zip', [
        bytes('Contents/Info.plist', 'plist'),
        ...added,
      ]);
      expect(
        () => materializeV3ApplePackage(source, temporary),
        throwsA(isA<SelectionV3Exception>()),
      );
      expect(temporary.listSync().map((entity) => entity.path), [source.path]);
    });
  }
}
