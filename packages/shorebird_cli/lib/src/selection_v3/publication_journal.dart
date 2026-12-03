import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';

/// Private recovery state for one publication. An exclusive OS lock covers the
/// full command, and each update replaces the previous snapshot atomically.
final class V3PublicationJournal {
  V3PublicationJournal._(this.directory, this._lock, this._state);

  static const _maxBytes = 4 * 1024 * 1024;
  static const _filename = 'publication.json';

  final Directory directory;
  final RandomAccessFile _lock;
  final SelectionV3Json _state;

  /// Open a new or previously saved publication with exactly the same scope.
  static V3PublicationJournal open(
    Directory directory,
    SelectionV3Json operation, {
    required Uri apiBase,
  }) {
    selectionV3HttpsUrl(apiBase.toString());
    requireV3(
      !apiBase.hasQuery,
      'publication_state',
      'publication API base contains a query',
    );
    final binding = {...operation, 'api_base': apiBase.toString()};
    final path = directory.absolute.path;
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      directory.createSync();
      if (!Platform.isWindows) {
        final chmod = Process.runSync('/bin/chmod', ['700', path]);
        requireV3(
          chmod.exitCode == 0,
          'publication_state',
          'cannot secure publication directory',
        );
      }
    }
    requireV3(
      FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.directory &&
          (Platform.isWindows || FileStat.statSync(path).mode & 0x3f == 0),
      'publication_state',
      'publication directory must be private',
    );
    final lock = _regularFile(
      directory,
      '.lock',
    ).openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      final file = _regularFile(directory, _filename);
      final state = file.existsSync()
          ? selectionV3Object(
              decodeSelectionV3Json(
                readV3File(file, _maxBytes),
                maximum: _maxBytes,
              ),
            )
          : <String, Object?>{'binding': binding};
      requireV3(
        selectionV3JsonDigest(state['binding']) ==
            selectionV3JsonDigest(binding),
        'publication_state',
        'publication directory belongs to a different operation',
      );
      final journal = V3PublicationJournal._(directory, lock, state);
      if (!file.existsSync()) journal._save();
      return journal;
    } catch (_) {
      lock.closeSync();
      rethrow;
    }
  }

  static File _regularFile(Directory directory, String name) {
    final path = p.join(directory.path, name);
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    requireV3(
      type == FileSystemEntityType.notFound ||
          type == FileSystemEntityType.file,
      'publication_state',
      'unexpected file type in publication directory',
    );
    return File(path);
  }

  void _save() {
    final snapshot = directory.createTempSync('.write-');
    try {
      final file = File(p.join(snapshot.path, _filename));
      file.writeAsStringSync(encodeSelectionV3Json(_state), flush: true);
      requireV3(
        file.lengthSync() <= _maxBytes,
        'publication_state',
        'publication journal exceeds its byte limit',
      );
      file.renameSync(_regularFile(directory, _filename).path);
    } finally {
      snapshot.deleteSync(recursive: true);
    }
  }

  /// Read one stored immutable value.
  Object? read(String key) => _state[key];

  /// Save one immutable value before performing the dependent network action.
  void record(String key, Object? value) {
    if (_state.containsKey(key)) {
      requireV3(
        selectionV3JsonDigest(_state[key]) == selectionV3JsonDigest(value),
        'publication_state',
        'publication state differs from the saved operation',
      );
      return;
    }
    _state[key] = value;
    _save();
  }

  /// Get a stable request body and UUID, persisting it before first use.
  SelectionV3Json request(String step, SelectionV3Json Function() build) {
    final key = 'request:$step';
    if (!_state.containsKey(key)) record(key, build());
    return selectionV3Object(_state[key]);
  }

  /// Verify both live and recovered receipts before accepting a completed step.
  Future<SelectionV3Json> complete(
    String step, {
    required Future<SelectionV3Json> Function() send,
    required void Function(SelectionV3Json) verify,
  }) async {
    final key = 'receipt:$step';
    final saved = _state[key];
    final receipt = saved == null ? await send() : selectionV3Object(saved);
    verify(receipt);
    if (saved == null) record(key, receipt);
    return receipt;
  }

  /// Get the private copy of a completed compiler transport.
  File transport(String arch) {
    requireV3(
      const {'aarch64', 'arm', 'x86', 'x86_64'}.contains(arch),
      'scope_mismatch',
      'unsupported publication architecture',
    );
    return _regularFile(directory, 'transport-$arch');
  }

  /// Release the publication lock.
  void close() => _lock.closeSync();
}
