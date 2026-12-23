import 'dart:async';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/archive_analysis/apple_zip_validator.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// A reference to a [Ditto] instance.
final dittoRef = create(Ditto.new);

/// The [Ditto] instance available in the current zone.
Ditto get ditto => read(dittoRef);

/// A wrapper around the `ditto` command.
/// https://ss64.com/mac/ditto.html
class Ditto {
  Future<ShorebirdProcessResult> _exec(List<String> args) =>
      process.run('ditto', args);

  /// Extracts the contents of a compressed archive at [source] to
  /// [destination].
  ///
  /// When [source] exists on disk, validates every ZIP entry and symlink via
  /// [AppleZipValidator] before invoking `ditto` so path traversal and
  /// escaping symlinks are rejected prior to extraction.
  Future<void> extract({
    required String source,
    required String destination,
  }) async {
    final sourceFile = File(source);
    if (sourceFile.existsSync()) {
      final input = InputFileStream(sourceFile.path);
      try {
        const validator = AppleZipValidator();
        final directory = validator.readDirectory(input);
        validator.validate(input, directory);
      } finally {
        input.closeSync();
      }
    }
    final result = await _exec(['-x', '-k', source, destination]);
    if (result.exitCode != 0) {
      throw Exception('Failed to extract: ${result.stderr}');
    }
  }

  /// Archives the contents of [source] to a compressed archive at
  /// [destination].
  Future<void> archive({
    required String source,
    required String destination,
    bool keepParent = false,
  }) async {
    final args = [
      '-c',
      '-k',
      if (keepParent) '--keepParent',
      source,
      destination,
    ];
    final result = await _exec(args);
    if (result.exitCode != 0) {
      throw Exception('Failed to archive: ${result.stderr}');
    }
  }
}
