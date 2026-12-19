import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/platform/platform.dart';
import 'package:test/test.dart';

import '../../helpers.dart';
import 'macho_fixture.dart';

void main() {
  useTempWorkingDirectory();
  group(MachO, () {
    group('architectures', () {
      File writeHeader(Uint8List bytes) => File(
        p.join(Directory.systemTemp.createTempSync().path, 'App'),
      )..writeAsBytesSync(bytes);

      Uint8List thin64Header(int cpuType) {
        final bytes = Uint8List(32);
        ByteData.sublistView(bytes)
          ..setUint32(0, 0xfeedfacf, Endian.little)
          ..setUint32(4, cpuType, Endian.little);
        return bytes;
      }

      test('reads the slice of a thin 64-bit Mach-O', () {
        expect(
          MachO.architectures(writeHeader(thin64Header(0x0100000c))),
          equals({Arch.arm64}),
        );
        expect(
          MachO.architectures(writeHeader(thin64Header(0x01000007))),
          equals({Arch.x86_64}),
        );
      });

      test('reads every slice of a 32-bit universal Mach-O', () {
        final bytes = Uint8List(8 + 2 * 20);
        ByteData.sublistView(bytes)
          ..setUint32(0, 0xcafebabe)
          ..setUint32(4, 2)
          ..setUint32(8, 0x0100000c)
          ..setUint32(28, 0x01000007);
        expect(
          MachO.architectures(writeHeader(bytes)),
          equals({Arch.arm64, Arch.x86_64}),
        );
      });

      test('reads every slice of a 64-bit universal Mach-O', () {
        final bytes = Uint8List(8 + 32);
        ByteData.sublistView(bytes)
          ..setUint32(0, 0xcafebabf)
          ..setUint32(4, 1)
          ..setUint32(8, 0x0100000c);
        expect(
          MachO.architectures(writeHeader(bytes)),
          equals({Arch.arm64}),
        );
      });

      test(
        'returns null when the file is missing, truncated, or not Mach-O',
        () {
          final dir = Directory.systemTemp.createTempSync();
          expect(
            MachO.architectures(File(p.join(dir.path, 'missing'))),
            isNull,
          );
          expect(MachO.architectures(writeHeader(Uint8List(4))), isNull);
          expect(
            MachO.architectures(writeHeader(thin64Header(0x000000ff))),
            isNull,
          );
          final truncatedFat = Uint8List(12);
          ByteData.sublistView(truncatedFat)
            ..setUint32(0, 0xcafebabe)
            ..setUint32(4, 2);
          expect(MachO.architectures(writeHeader(truncatedFat)), isNull);
        },
      );
    });

    group('debugInfoSize', () {
      File fixture(String name) =>
          File(p.join(fixturesDirectory, 'dsym', name));

      test('returns the size of __debug_info', () {
        expect(MachO.debugInfoSize(fixture('with_debug_info.dwarf')), 69);
      });

      test('returns 0 when the dSYM has no __debug_info', () {
        expect(MachO.debugInfoSize(fixture('no_debug_info.dwarf')), 0);
      });

      test('returns null for a file that is not a 64-bit Mach-O', () {
        final elf = File(
          p.join(Directory.systemTemp.createTempSync().path, 'app.symbols'),
        )..writeAsBytesSync([0x7f, 0x45, 0x4c, 0x46, ...List.filled(60, 0)]);
        expect(MachO.debugInfoSize(elf), isNull);
      });

      test('returns null for a truncated Mach-O', () {
        final bytes = fixture('with_debug_info.dwarf').readAsBytesSync();
        final directory = Directory.systemTemp.createTempSync();
        for (final length in [36, 160, 200]) {
          final file = File(p.join(directory.path, 'app.symbols'))
            ..writeAsBytesSync(bytes.sublist(0, length));
          expect(MachO.debugInfoSize(file), isNull, reason: '$length bytes');
        }
      });

      test('returns null for a load command smaller than its header', () {
        // Zero the first load command's cmdsize, at offset 32 + 4.
        final bytes = fixture('with_debug_info.dwarf').readAsBytesSync()
          ..setRange(36, 40, [0, 0, 0, 0]);
        final file = File(
          p.join(Directory.systemTemp.createTempSync().path, 'app.symbols'),
        )..writeAsBytesSync(bytes);
        expect(MachO.debugInfoSize(file), isNull);
      });

      test('returns null for a file shorter than a Mach-O header', () {
        final file = File(
          p.join(Directory.systemTemp.createTempSync().path, 'app.symbols'),
        )..writeAsBytesSync([0xcf, 0xfa]);
        expect(MachO.debugInfoSize(file), isNull);
      });
    });
  });
  for (final wide in [false, true]) {
    for (final endian in [Endian.big, Endian.little]) {
      test('normalizes exact UUID for thin wide=$wide endian=$endian', () {
        final a = image(wide: wide, endian: endian);
        final b = image(wide: wide, endian: endian, uuid: 2);
        expect(MachO.normalizedUUIDBytes(a), MachO.normalizedUUIDBytes(b));
        b[b.length - 1]++;
        expect(
          MachO.normalizedUUIDBytes(a),
          isNot(MachO.normalizedUUIDBytes(b)),
        );
      });
      test('normalizes universal wide=$wide endian=$endian', () {
        final a = universal(image(), wide: wide, endian: endian);
        final b = universal(image(uuid: 2), wide: wide, endian: endian);
        expect(MachO.normalizedUUIDBytes(a), MachO.normalizedUUIDBytes(b));
        b[b.length - 1]++;
        expect(
          MachO.normalizedUUIDBytes(a),
          isNot(MachO.normalizedUUIDBytes(b)),
        );
      });
    }
  }
  for (final wide in [false, true]) {
    test('visits every universal slice wide=$wide', () {
      final a = universal(image(), wide: wide, secondSlice: image());
      final same = universal(
        image(uuid: 2),
        wide: wide,
        secondSlice: image(uuid: 3),
      );
      expect(MachO.normalizedUUIDBytes(a), MachO.normalizedUUIDBytes(same));
      final changed = universal(
        image(),
        wide: wide,
        secondSlice: image()..last = 7,
      );
      expect(
        MachO.normalizedUUIDBytes(a),
        isNot(MachO.normalizedUUIDBytes(changed)),
      );
      final overlap = Uint8List.fromList(a);
      final data = ByteData.sublistView(overlap);
      if (wide) {
        data.setUint64(48, 128);
      } else {
        data.setUint32(36, 128);
      }
      expect(() => MachO.normalizedUUIDBytes(overlap), throwsFormatException);
    });
  }
  test('debug classification requires every slice to be MH_DSYM', () {
    final debug = image();
    ByteData.sublistView(debug).setUint32(12, 0xa, Endian.little);
    expect(MachO.isDebugSymbols(debug), isTrue);
    expect(MachO.isDebugSymbols(universal(debug, secondSlice: debug)), isTrue);
    expect(
      MachO.isDebugSymbols(universal(debug, secondSlice: image())),
      isFalse,
    );
  });
  for (final wide in [false, true]) {
    for (final endian in [Endian.little, Endian.big]) {
      test('validates signed containment wide=$wide endian=$endian', () {
        expect(
          MachO.hasCodeSignature(signedImage(wide: wide, endian: endian)),
          isTrue,
        );
        final header = wide ? 32 : 28;
        final segmentSize = wide ? 72 : 56;
        final signature = header + segmentSize * 2;
        final mutations = <void Function(ByteData)>[
          // Signature points at bytes declared as executable text.
          (d) =>
              d.setUint32(signature + 8, header + segmentSize * 2 + 16, endian),
          // A text segment overlaps the otherwise bounded signature.
          (d) {
            if (wide) {
              d.setUint64(header + 48, d.lengthInBytes, endian);
            } else {
              d.setUint32(header + 36, d.lengthInBytes, endian);
            }
          },
          // The signature's LINKEDIT allocation lies outside the file.
          (d) {
            if (wide) {
              d.setUint64(header + segmentSize + 48, d.lengthInBytes, endian);
            } else {
              d.setUint32(header + segmentSize + 36, d.lengthInBytes, endian);
            }
          },
          // LINKEDIT must be non-executable in both protection fields.
          (d) =>
              d.setUint32(header + segmentSize + (wide ? 56 : 40), 5, endian),
          (d) =>
              d.setUint32(header + segmentSize + (wide ? 60 : 44), 5, endian),
          // Segment width and section count must match the command size.
          (d) => d.setUint32(header, wide ? 1 : 0x19, endian),
          (d) =>
              d.setUint32(header + segmentSize + (wide ? 64 : 48), 1, endian),
        ];
        for (final mutate in mutations) {
          final bytes = signedImage(wide: wide, endian: endian);
          mutate(ByteData.sublistView(bytes));
          expect(() => MachO.hasCodeSignature(bytes), throwsFormatException);
        }
      });
    }
  }
  test('short non-native data is safe to inspect', () {
    for (var i = 0; i < 4; i++) {
      expect(MachO.isMachOBytes(List.filled(i, 0)), isFalse);
    }
  });
  test(
    'rejects truncated headers, malformed command bounds and UUID sizes',
    () {
      final inputs = <Uint8List>[
        Uint8List.sublistView(image(), 0, 4),
        image()..buffer.asByteData().setUint32(36, 0, Endian.little),
        image()..buffer.asByteData().setUint32(36, 32, Endian.little),
        image()..buffer.asByteData().setUint32(20, 0xffffffff, Endian.little),
        universal(image())..buffer.asByteData().setUint32(16, 0xfffffff0),
        universal(image())..buffer.asByteData().setUint32(8, 7),
      ];
      for (final input in inputs) {
        expect(() => MachO.normalizedUUIDBytes(input), throwsFormatException);
      }
    },
  );
}
