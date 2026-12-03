import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart' hide ZLibDecoder;
import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/archive_analysis/native_zip_validator.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';

/// The original archive name supplies the expected Apple layout. The caller
/// retains and hashes the ZIP while the verifier inspects the derived tree.
Directory materializeV3ApplePackage(File archive, Directory privateDirectory) {
  final name = p.basename(archive.path);
  final extension = const ['.xcarchive', '.app', '.xcframework'].firstWhere(
    (suffix) => name.endsWith('$suffix.zip'),
    orElse: () => throw const SelectionV3Exception(
      'scope_mismatch',
      'unrecognized Apple release archive layout',
    ),
  );
  requireV3(
    archive.lengthSync() > 0 && archive.lengthSync() <= selectionV3PackageBytes,
    'malformed',
    'Apple release archive size',
  );
  final input = InputFileStream(archive.path);
  final scratch = privateDirectory.createTempSync('apple-package-');
  final root = Directory(
    p.join(
      scratch.path,
      extension == '.xcframework' ? 'App.xcframework' : 'release$extension',
    ),
  );
  try {
    final entries = _inspect(input);
    final top = entries.keys.map((name) => name.split('/').first).toSet()
      ..remove('__MACOSX');
    final wrapped = top.where((name) => name.endsWith(extension)).toList();
    final String? prefix;
    if (wrapped.isEmpty) {
      prefix = null;
    } else if (wrapped.length == 1 &&
        top.length == 1 &&
        entries[wrapped.single]?.isDirectory != false) {
      prefix = wrapped.single;
    } else {
      throw const SelectionV3Exception(
        'scope_mismatch',
        'ambiguous Apple release archive root',
      );
    }
    final physical = <String, _Entry>{
      for (final entry in entries.entries)
        if (prefix == null
            ? !entry.key.startsWith('__MACOSX/') && entry.key != '__MACOSX'
            : entry.key.startsWith('$prefix/'))
          (prefix == null ? entry.key : entry.key.substring(prefix.length + 1)):
              entry.value,
    };
    final layout = switch (extension) {
      '.xcarchive' => 'Products/Applications/',
      '.app' => 'Contents/',
      _ => 'ios-arm64/App.framework/',
    };
    requireV3(
      physical.keys.any((name) => name.startsWith(layout)),
      'scope_mismatch',
      'missing Apple package layout',
    );
    final directories = <String>{};
    for (final entry in physical.entries) {
      if (entry.value.isDirectory) directories.add(entry.key);
      var parent = p.posix.dirname(entry.key);
      while (parent != '.') {
        requireV3(
          physical[parent]?.isDirectory ?? true,
          'malformed',
          'archive file used as ancestor',
        );
        directories.add(parent);
        parent = p.posix.dirname(parent);
      }
    }
    final links = <String, String>{
      for (final entry in physical.entries)
        if (entry.value.link case final String target) entry.key: target,
    };
    for (final name in links.keys) {
      _validateLink(name, links, directories, physical);
    }
    root.createSync();
    String path(String name) => p.joinAll([root.path, ...name.split('/')]);
    final ordered = directories.toList()..sort();
    for (final name in ordered) {
      final directory = Directory(path(name));
      requireV3(
        !directory.existsSync(),
        'malformed',
        'Apple ZIP directory aliases another path',
      );
      directory.createSync();
    }
    for (final entry in physical.entries) {
      if (entry.value.isDirectory || entry.value.link != null) continue;
      final file = File(path(entry.key))..createSync(exclusive: true);
      final output = file.openSync(mode: FileMode.write);
      try {
        _extract(entry.value.header, output.writeFromSync);
      } finally {
        output.closeSync();
      }
    }
    // Nothing is created through a link. Only package-contained framework
    // links and their already materialized targets exist at this point.
    for (final MapEntry(key: name, value: target) in links.entries) {
      Link(path(name)).createSync(target);
    }
    return root;
  } on SelectionV3Exception {
    scratch.deleteSync(recursive: true);
    rethrow;
  } on Object {
    scratch.deleteSync(recursive: true);
    throw const SelectionV3Exception(
      'malformed',
      'could not materialize the Apple release archive',
    );
  } finally {
    input.closeSync();
  }
}

class _Entry {
  const _Entry(this.header, this.isDirectory, this.link);

  final ZipFileHeader header;
  final bool isDirectory;
  final String? link;
}

Map<String, _Entry> _inspect(InputFileStream input) {
  const validator = NativeZipValidator('Apple release');
  final directory = validator.readDirectory(input);
  requireV3(
    directory.fileHeaders.length <= 65536,
    'malformed',
    'Apple ZIP member limit',
  );
  final entries = <String, _Entry>{};
  final names = <String, String>{};
  final sizes = directory.fileHeaders.map((header) => header.uncompressedSize);
  var total = 0;
  for (final size in sizes) {
    requireV3(
      size >= 0 && size <= selectionV3PackageBytes - total,
      'malformed',
      'Apple ZIP expansion limit',
    );
    total += size;
  }
  for (final header in directory.fileHeaders) {
    final spelling = header.filename;
    final folder = spelling.endsWith('/');
    final name = folder ? spelling.substring(0, spelling.length - 1) : spelling;
    final parts = name.split('/');
    requireV3(
      parts.every(_safePart) && !entries.containsKey(name),
      'malformed',
      'invalid or duplicate Apple ZIP path',
    );
    var prefix = '';
    for (final segment in parts) {
      prefix = '$prefix/$segment';
      requireV3(
        names.putIfAbsent(prefix.toUpperCase(), () => prefix) == prefix,
        'malformed',
        'Apple ZIP case alias',
      );
    }
    final type = (header.externalFileAttributes >> 16) & 0xf000;
    final flags = header.externalFileAttributes & 0xffff;
    final symbolic = type == 0xa000 && header.versionMadeBy >> 8 == 3;
    requireV3(
      (symbolic || const {0, 0x8000, 0x4000}.contains(type)) &&
          ((type == 0x4000) == folder || type == 0) &&
          (flags & 0x448 == 0) &&
          (flags & 0x10 == 0 || folder) &&
          (!folder || header.uncompressedSize == 0),
      'malformed',
      'unsupported Apple ZIP entry type',
    );
    validator.validateEntry(
      input,
      directory,
      header,
      allowSymbolicLinks: symbolic,
    );
    String? link;
    if (symbolic) {
      requireV3(
        header.uncompressedSize <= 4096,
        'malformed',
        'Apple ZIP link length',
      );
      final bytes = <int>[];
      _extract(header, bytes.addAll);
      link = utf8.decode(bytes);
      final components = link.split('/');
      requireV3(
        components.every(
          (part) => part == '.' || part == '..' || _safePart(part),
        ),
        'malformed',
        'invalid or absolute Apple ZIP link target',
      );
    }
    entries[name] = _Entry(header, folder, link);
  }
  return entries;
}

bool _safePart(String part) =>
    part.isNotEmpty &&
    part != '.' &&
    part != '..' &&
    !RegExp(r'[\x00-\x1f\x7f\\:]').hasMatch(part) &&
    part.length <= 255;

void _validateLink(
  String name,
  Map<String, String> links,
  Set<String> directories,
  Map<String, _Entry> entries,
) {
  final parent = p.posix.dirname(name);
  final resolved = parent == '.' ? <String>[] : parent.split('/');
  final remaining = links[name]!.split('/');
  var hops = 0;
  while (remaining.isNotEmpty) {
    final part = remaining.removeAt(0);
    if (part == '.') continue;
    if (part == '..') {
      requireV3(
        resolved.isNotEmpty,
        'malformed',
        'Apple ZIP link leaves the package',
      );
      resolved.removeLast();
      continue;
    }
    resolved.add(part);
    final node = resolved.join('/');
    if (links[node] case final String target) {
      requireV3(++hops <= 40, 'malformed', 'cyclic Apple ZIP link');
      resolved.removeLast();
      remaining.insertAll(0, target.split('/'));
    } else {
      requireV3(
        directories.contains(node) ||
            (remaining.isEmpty && entries.containsKey(node)),
        'malformed',
        'Apple ZIP link target is unavailable',
      );
    }
  }
}

void _extract(ZipFileHeader header, void Function(List<int>) write) {
  final source = header.file!.getStream(decompress: false);
  final output = _MeasuredSink(header.uncompressedSize, write);
  final Sink<List<int>> resolved = header.compressionMethod == 0
      ? output
      : ZLibDecoder(raw: true).startChunkedConversion(output);
  while (source.length > 0) {
    final count = source.length < 16 * 1024 ? source.length : 16 * 1024;
    resolved.add(source.readBytes(count).toUint8List());
  }
  resolved.close();
  requireV3(
    output.count == header.uncompressedSize && output.crc == header.crc32,
    'malformed',
    'invalid Apple ZIP content',
  );
}

class _MeasuredSink implements Sink<List<int>> {
  _MeasuredSink(this.maximum, this.write);

  final int maximum;
  final void Function(List<int>) write;
  int count = 0;
  int crc = 0;

  @override
  void add(List<int> bytes) {
    requireV3(
      bytes.length <= maximum - count,
      'malformed',
      'Apple ZIP member exceeds its declared length',
    );
    crc = getCrc32(bytes, crc);
    count += bytes.length;
    write(bytes);
  }

  @override
  void close() {}
}
