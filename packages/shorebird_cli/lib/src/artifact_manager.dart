// cspell:words archs xcarchive xcframework
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:clock/clock.dart';
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/archive_analysis/portable_zip_namespace_validator.dart';
import 'package:shorebird_cli/src/archive_analysis/release_supplement_validator.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/cache_pruning.dart';
import 'package:shorebird_cli/src/executables/executables.dart';
import 'package:shorebird_cli/src/extensions/directory.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/http_client/publication_http_client.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/platform/desktop_architecture.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_code_push_protocol/shorebird_code_push_protocol.dart';
import 'package:stream_transform/stream_transform.dart';

/// A reference to a [ArtifactManager] instance.
final artifactManagerRef = create(ArtifactManager.new);

/// The [ArtifactManager] instance available in the current zone.
ArtifactManager get artifactManager => read(artifactManagerRef);

/// {@template file_download}
/// Used to monitor the progress of a file download and retrieve the file once
/// it has been downloaded.
/// {@endtemplate}
class FileDownload {
  /// {@macro file_download}
  FileDownload({required this.file, required this.progress});

  /// The file that is being downloaded. Await this to get the downloaded file.
  final Future<File> file;

  /// The progress of the download as a stream of doubles between 0 and 1.
  final Stream<double> progress;
}

class _PresignedArtifactDownloadException implements Exception {
  const _PresignedArtifactDownloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Manages artifacts for the Shorebird CLI.
class ArtifactManager {
  /// Creates an artifact manager with optional transport overrides for tests.
  ArtifactManager({
    http.Client Function()? createPresignedArtifactClient,
    Duration presignedArtifactTimeout = const Duration(minutes: 5),
    int maxReleaseArtifactBytes = defaultMaxReleaseArtifactBytes,
  }) : _createPresignedArtifactClient =
           createPresignedArtifactClient ?? _newPresignedArtifactClient,
       _presignedArtifactTimeout = presignedArtifactTimeout,
       _maxReleaseArtifactBytes = maxReleaseArtifactBytes {
    if (maxReleaseArtifactBytes <= 0) {
      throw ArgumentError.value(
        maxReleaseArtifactBytes,
        'maxReleaseArtifactBytes',
        'Must be positive.',
      );
    }
  }

  final http.Client Function() _createPresignedArtifactClient;
  final Duration _presignedArtifactTimeout;
  final int _maxReleaseArtifactBytes;

  /// Default maximum size (2 GiB) for downloaded release artifacts.
  /// Matches the server's release artifact upload limit.
  static const defaultMaxReleaseArtifactBytes = 2 << 30;

  /// Default maximum total uncompressed size (4 GiB) when extracting archives.
  static const defaultMaxExtractedArchiveBytes = 4 << 30;

  static http.Client _newPresignedArtifactClient() =>
      publicationHttpClient(autoUncompress: false);

  static final _presignedArtifactAuthority = RegExp(
    r'^https://(?:[a-z0-9._-]+|\[[0-9a-f:.]+\])(?::([0-9]+))?(?=[/?#]|$)',
    caseSensitive: false,
  );
  static final _invalidPresignedArtifactUrl = RegExp(
    r'[\x00-\x20\x7f\\]|%(?![0-9a-fA-F]{2})',
  );
  static const _artifactSizeMismatch = _PresignedArtifactDownloadException(
    'Artifact download size differs from the release record.',
  );

  static const _invalidArtifactSize = FormatException(
    'The server returned an invalid release artifact size. '
    'Expected between 1 byte and 2 GiB.',
  );

  bool _isValidReleaseArtifactSize(int size) =>
      size > 0 && size <= _maxReleaseArtifactBytes;

  /// Downloads a release artifact from its storage URL without API credentials
  /// or redirects. Enforces the recorded [expectedSize] while streaming.
  /// [message] enables progress reporting.
  Future<File> downloadPresignedArtifact(
    String url, {
    required int expectedSize,
    String? outputPath,
    String? message,
  }) async {
    Future<FileDownload> start() async {
      if (!_isValidReleaseArtifactSize(expectedSize)) {
        throw _invalidArtifactSize;
      }
      final authority = _presignedArtifactAuthority.firstMatch(url);
      final explicitPort = authority?.group(1);
      final port = explicitPort == null ? 443 : int.tryParse(explicitPort) ?? 0;
      final uri =
          authority != null &&
              port >= 1 &&
              port <= 65535 &&
              !_invalidPresignedArtifactUrl.hasMatch(url)
          ? Uri.tryParse(url)
          : null;
      if (uri == null ||
          uri.hasFragment ||
          uri.host == '.' ||
          uri.host == '..') {
        throw const FormatException(
          'The server returned an invalid or insecure artifact download URL.',
        );
      }

      return _startStreamingDownload((onProgress) async {
        final client = retryingHttpClient(_createPresignedArtifactClient());
        final abort = Completer<void>();
        final deadline = Timer(_presignedArtifactTimeout, abort.complete);
        Directory? temporaryDirectory;
        var keepDirectory = false;
        try {
          final request =
              http.AbortableRequest(
                  'GET',
                  uri,
                  abortTrigger: abort.future,
                )
                ..followRedirects = false
                ..headers[HttpHeaders.acceptEncodingHeader] = 'identity';
          final response = await client
              .send(request)
              .timeout(
                _presignedArtifactTimeout,
              );
          if (response.statusCode != HttpStatus.ok || response.isRedirect) {
            await response.stream.listen(null).cancel();
            throw _PresignedArtifactDownloadException(
              'Artifact download failed (HTTP ${response.statusCode}).',
            );
          }
          final contentLength = response.contentLength;
          if (contentLength != null && contentLength != expectedSize) {
            await response.stream.listen(null).cancel();
            throw _artifactSizeMismatch;
          }
          final parent = outputPath == null
              ? Directory.systemTemp
              : File(outputPath).parent;
          temporaryDirectory = await parent.createTemp('shorebird-download-');
          final file = await _writeResponseToFile(
            response,
            File(p.join(temporaryDirectory.path, 'artifact')),
            onProgress,
            expectedSize: expectedSize,
            maxBytes: _maxReleaseArtifactBytes,
          );
          if (abort.isCompleted) {
            throw const _PresignedArtifactDownloadException(
              'Artifact download timed out.',
            );
          }
          if (outputPath != null) return await file.rename(outputPath);
          keepDirectory = true;
          return file;
        } on _PresignedArtifactDownloadException {
          rethrow;
        } on Object {
          // A transport exception can include the full storage URL.
          throw _PresignedArtifactDownloadException(
            abort.isCompleted
                ? 'Artifact download timed out.'
                : 'Artifact download failed.',
          );
        } finally {
          deadline.cancel();
          client.close();
          if (!keepDirectory) temporaryDirectory?.deleteTemporarySync();
        }
      });
    }

    if (message == null) return (await start()).file;
    return _downloadWithProgress(start, message: message);
  }

  /// Generates a binary diff between two files and returns the path to the
  /// output diff file.
  Future<String> createDiff({
    required String releaseArtifactPath,
    required String patchArtifactPath,
  }) async {
    if (!File(releaseArtifactPath).existsSync()) {
      throw FileSystemException(
        'Release artifact does not exist',
        releaseArtifactPath,
      );
    }

    if (!File(patchArtifactPath).existsSync()) {
      throw FileSystemException(
        'Patch artifact does not exist',
        patchArtifactPath,
      );
    }

    final tempDir = await Directory.systemTemp.createTemp();
    final diffPath = p.join(tempDir.path, 'diff.patch');

    await patchExecutable.run(
      releaseArtifactPath: releaseArtifactPath,
      patchArtifactPath: patchArtifactPath,
      diffPath: diffPath,
    );

    return diffPath;
  }

  /// Downloads the file at the given [uri] to a [outputPath] if provided or a
  /// temporary directory if not.
  ///
  /// Returns the downloaded [File].
  Future<File> downloadFile(Uri uri, {String? outputPath}) async {
    final download = await startFileDownload(uri, outputPath: outputPath);
    return download.file;
  }

  /// Downloads the file at the given [uri] to a [outputPath] if provided or a
  /// temporary directory if not.
  ///
  /// Returns a [FileDownload] object containing the [Future<File>] and a
  /// [Stream] of download progress updates.
  @visibleForTesting
  Future<FileDownload> startFileDownload(Uri uri, {String? outputPath}) async {
    final request = http.Request('GET', uri);
    final response = await httpClient.send(request);

    if (response.statusCode != HttpStatus.ok) {
      await response.stream.listen(null).cancel();
      throw Exception(
        '''Failed to download file: ${response.statusCode} ${response.reasonPhrase}''',
      );
    }

    final contentLength = response.contentLength;
    if (contentLength != null && contentLength > _maxReleaseArtifactBytes) {
      await response.stream.listen(null).cancel();
      throw _PresignedArtifactDownloadException(
        'Artifact download exceeded maximum allowed size of '
        '$_maxReleaseArtifactBytes bytes.',
      );
    }

    return _startStreamingDownload((onProgress) async {
      final parent = outputPath == null
          ? Directory.systemTemp
          : File(outputPath).parent;
      final temporaryDirectory = await parent.createTemp('shorebird-download-');
      var keepDirectory = false;
      try {
        final stagedFile = await _writeResponseToFile(
          response,
          File(p.join(temporaryDirectory.path, 'artifact')),
          onProgress,
          maxBytes: _maxReleaseArtifactBytes,
        );
        if (outputPath != null) {
          return await stagedFile.rename(outputPath);
        }
        keepDirectory = true;
        return stagedFile;
      } finally {
        if (!keepDirectory) temporaryDirectory.deleteTemporarySync();
      }
    });
  }

  FileDownload _startStreamingDownload(
    Future<File> Function(void Function(double)) writeFile,
  ) {
    final progress = StreamController<double>();
    Future<File> write() async {
      try {
        return await writeFile((value) {
          if (progress.hasListener) progress.add(value);
        });
      } finally {
        unawaited(progress.close());
      }
    }

    return FileDownload(file: write(), progress: progress.stream);
  }

  Future<File> _writeResponseToFile(
    http.StreamedResponse response,
    File outFile,
    void Function(double) onProgress, {
    int? expectedSize,
    int? maxBytes,
  }) async {
    final output = await outFile.open(mode: FileMode.write);
    try {
      var downloadedBytes = 0;
      final limit = expectedSize ?? maxBytes;
      final totalBytes = expectedSize ?? response.contentLength;
      await for (final chunk in response.stream) {
        if (limit != null && chunk.length > limit - downloadedBytes) {
          throw expectedSize != null
              ? _artifactSizeMismatch
              : _PresignedArtifactDownloadException(
                  'Artifact download exceeded maximum allowed size of '
                  '$limit bytes.',
                );
        }
        await output.writeFrom(chunk);
        downloadedBytes += chunk.length;
        if (totalBytes != null && totalBytes > 0) {
          onProgress(downloadedBytes / totalBytes);
        }
      }
      if (expectedSize != null && downloadedBytes != expectedSize) {
        throw _artifactSizeMismatch;
      }
    } finally {
      await output.close();
    }
    return outFile;
  }

  /// Downloads the file at the given [uri] to a temporary location and logs
  /// progress updates as "[message] (XX%)". Progress updates happen at most
  /// once every 250 milliseconds. If the download fails, the progress message
  /// will be updated to "[message] failed: Exception", where "Exception" is the
  /// error message.
  ///
  /// Returns the downloaded [File].
  Future<File> downloadWithProgressUpdates(
    Uri uri, {
    required String message,
    Duration throttleDuration = const Duration(milliseconds: 250),
    String? outputPath,
  }) => _downloadWithProgress(
    () => startFileDownload(uri, outputPath: outputPath),
    message: message,
    throttleDuration: throttleDuration,
  );

  Future<File> _downloadWithProgress(
    Future<FileDownload> Function() start, {
    required String message,
    Duration throttleDuration = const Duration(milliseconds: 250),
  }) async {
    final downloadProgress = logger.progress(message);
    StreamSubscription<double>? subscription;
    try {
      final download = await start();
      subscription = download.progress
          .throttle(throttleDuration, trailing: true)
          .listen((progress) {
            downloadProgress.update(
              '$message (${(progress * 100).toStringAsFixed(0)}%)',
            );
          });

      final artifactFile = await download.file;
      downloadProgress.complete('$message (100%)');
      return artifactFile;
    } catch (e) {
      downloadProgress.fail('$message failed: $e');
      rethrow;
    } finally {
      await subscription?.cancel();
    }
  }

  /// Downloads [artifact], or reuses the copy an earlier run downloaded, so
  /// patching the same release again does not fetch it again
  /// (shorebirdtech/shorebird#3874).
  ///
  /// Cached copies live in [Cache.shorebirdReleaseArtifactsDirectory], named
  /// by artifact id and hash, and are reused only while their sha256 still
  /// matches the hash the server recorded at release. Each download goes to
  /// its own temporary directory there, so concurrent runs never write the
  /// same file, and a failed download is deleted. Invalid hash metadata and
  /// downloads whose hashes do not match are rejected before patching.
  /// [Cache.pruneUnusedReleaseArtifacts] removes copies that go unused.
  Future<File> downloadReleaseArtifact(
    ReleaseArtifact artifact, {
    required String message,
  }) async {
    // Release uploads produce hexadecimal SHA-256 digests. Validate metadata
    // before using it in a path or accessing the cache or network, and accept
    // either hex case while keeping a single canonical cache entry.
    if (artifact.hash.length != 64 ||
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(artifact.hash)) {
      final error =
          'Release artifact ${artifact.id} has an invalid SHA-256 hash; '
          'expected exactly 64 hexadecimal characters.';
      logger.err(error);
      throw FormatException(error);
    }
    if (!_isValidReleaseArtifactSize(artifact.size)) {
      logger.err(_invalidArtifactSize.message);
      throw _invalidArtifactSize;
    }
    final expectedHash = artifact.hash.toLowerCase();
    final directory = Cache.shorebirdReleaseArtifactsDirectory;
    final cached = File(
      p.join(directory.path, '${artifact.id}-$expectedHash'),
    );
    // Recording the use before hashing keeps another run's prune from
    // deleting the copy while it is hashed.
    if (_markUsedIfExists(cached)) {
      final progress = logger.progress(message);
      if (cached.lengthSync() == artifact.size &&
          await _sha256Of(cached) == expectedHash) {
        progress.complete('$message (cached)');
        return cached;
      }
      progress.cancel();
      logger.detail('Cached ${cached.path} does not match its hash');
      deleteIgnoringErrors(cached);
    }

    directory.createSync(recursive: true);
    final downloadDirectory = directory.createTempSync(
      Cache.releaseArtifactDownloadPrefix,
    );
    final File downloaded;
    try {
      downloaded = await downloadPresignedArtifact(
        artifact.url,
        expectedSize: artifact.size,
        message: message,
        outputPath: p.join(downloadDirectory.path, p.basename(cached.path)),
      );
      final actualHash = await _sha256Of(downloaded);
      if (actualHash != expectedHash) {
        final error =
            'Release artifact ${artifact.id} failed SHA-256 verification: '
            'expected $expectedHash, got $actualHash. '
            'Run the command again to download it again.';
        logger.err(error);
        throw Exception(error);
      }
    } catch (_) {
      downloadDirectory.deleteTemporarySync();
      rethrow;
    }

    try {
      final file = downloaded.renameSync(cached.path);
      downloadDirectory.deleteTemporarySync();
      return file;
    } on FileSystemException catch (error) {
      // Another run may hold the cached copy open (Windows). This run's
      // download is just as good, and pruning removes its directory later.
      logger.detail('Unable to cache ${cached.path}: $error');
      return downloaded;
    }
  }

  /// Sets [file]'s modification time to now, returning false if it does not
  /// exist (or can't be touched), so a missing copy is downloaded rather
  /// than recreated empty.
  static bool _markUsedIfExists(File file) {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    try {
      file.setLastModifiedSync(clock.now());
      return true;
    } on FileSystemException catch (error) {
      logger.detail('Unable to reuse ${file.path}: $error');
      return false;
    }
  }

  static Future<String> _sha256Of(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();

  /// Validates that an archive entry path [name] cannot escape
  /// [outputDirectoryPath] via path traversal, absolute paths, drive letters,
  /// or control characters.
  static void validateArchiveEntryPath(
    String name,
    String outputDirectoryPath,
  ) {
    if (name.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(name) ||
        name.startsWith('/') ||
        name.startsWith(r'\') ||
        RegExp('^[A-Za-z]:').hasMatch(name)) {
      throw ArchiveException('Archive contains an unsafe path.');
    }
    final normalized = name.replaceAll(r'\', '/');
    final trimmed = normalized.endsWith('/')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    if (trimmed.isEmpty) {
      throw ArchiveException('Archive contains an unsafe path.');
    }
    final segments = trimmed.split('/');
    for (final segment in segments) {
      if (segment.isEmpty || segment == '.' || segment == '..') {
        throw ArchiveException('Archive contains an unsafe path.');
      }
    }
    final canonicalRoot = p.canonicalize(outputDirectoryPath);
    final canonicalTarget = p.canonicalize(
      p.joinAll([canonicalRoot, ...segments]),
    );
    if (!p.isWithin(canonicalRoot, canonicalTarget)) {
      throw ArchiveException('Archive contains an unsafe path.');
    }
  }

  /// Validates every central directory record in a ZIP archive before any
  /// entry is decompressed or written to disk.
  static void validateZipDirectorySafe(
    InputFileStream input, {
    required String outputDirectoryPath,
    int maxTotalBytes = defaultMaxExtractedArchiveBytes,
  }) {
    final directory = ZipDirectory()..read(input);
    if (directory.filePosition < 0) {
      throw ArchiveException('Invalid ZIP archive.');
    }
    var totalBytes = 0;
    for (final header in directory.fileHeaders) {
      validateArchiveEntryPath(header.filename, outputDirectoryPath);
      final unixType = (header.externalFileAttributes >> 16) & 0xf000;
      final dosAttributes = header.externalFileAttributes & 0xffff;
      if (unixType == 0xa000 || (dosAttributes & 0x400) != 0) {
        throw ArchiveException(
          'Archive contains a symbolic link, which is not allowed.',
        );
      }
      if (!{0, 0x8000, 0x4000}.contains(unixType)) {
        throw ArchiveException(
          'Archive contains an unsupported file type.',
        );
      }
      if (header.uncompressedSize < 0 ||
          header.uncompressedSize > maxTotalBytes - totalBytes) {
        throw ArchiveException(
          'Archive exceeds maximum extracted size of $maxTotalBytes bytes.',
        );
      }
      totalBytes += header.uncompressedSize;
    }
    input.position = 0;
  }

  /// Validates every decoded entry of [archive] (ZIP or TAR) against path
  /// traversal, symlinks/hard links, special file types, and size bombs.
  static void validateDecodedArchiveSafe(
    Archive archive, {
    required String outputDirectoryPath,
    int maxTotalBytes = defaultMaxExtractedArchiveBytes,
  }) {
    var totalBytes = 0;
    for (final entry in archive) {
      validateArchiveEntryPath(entry.name, outputDirectoryPath);
      final unixType = entry.mode & 0xf000;
      if (entry.isSymbolicLink || entry.isHardLink || unixType == 0xa000) {
        throw ArchiveException(
          'Archive contains a symbolic or hard link, which is not allowed.',
        );
      }
      if (unixType != 0 && !{0x8000, 0x4000}.contains(unixType)) {
        throw ArchiveException(
          'Archive contains an unsupported file type.',
        );
      }
      if (entry.isFile) {
        if (entry.size < 0 || entry.size > maxTotalBytes - totalBytes) {
          throw ArchiveException(
            'Archive exceeds maximum extracted size of $maxTotalBytes bytes.',
          );
        }
        totalBytes += entry.size;
      }
    }
  }

  /// Safely validates and extracts a ZIP archive to [outputDirectory] in a
  /// separate isolate, refusing path traversal, symlinks, special files,
  /// checksum corruption, and oversized extractions before writing to disk.
  static Future<void> extractZipSafe({
    required File zipFile,
    required Directory outputDirectory,
    int maxSize = defaultMaxExtractedArchiveBytes,
  }) async {
    final zipPath = zipFile.path;
    final outPath = outputDirectory.path;
    await Isolate.run(() async {
      final inputStream = InputFileStream(zipPath);
      try {
        validateZipDirectorySafe(
          inputStream,
          outputDirectoryPath: outPath,
          maxTotalBytes: maxSize,
        );
        final archive = ZipDecoder().decodeStream(inputStream, verify: true);
        validateDecodedArchiveSafe(
          archive,
          outputDirectoryPath: outPath,
          maxTotalBytes: maxSize,
        );
        await extractArchiveToDisk(
          archive,
          outPath,
          throwOnError: true,
          maxSize: maxSize,
        );
      } finally {
        inputStream.closeSync();
      }
    });
  }

  /// Safely validates and extracts a TAR (or `.tar.gz`) archive to
  /// [outputDirectory] in a separate isolate, refusing tar-slip path
  /// traversal, symlinks, hard links, special files, and oversized extractions.
  static Future<void> extractTarSafe({
    required File tarFile,
    required Directory outputDirectory,
    bool gzip = false,
    int maxSize = defaultMaxExtractedArchiveBytes,
  }) async {
    final tarPath = tarFile.path;
    final outPath = outputDirectory.path;
    await Isolate.run(() async {
      final inputStream = InputFileStream(tarPath);
      try {
        final tarInput = gzip
            ? const GZipDecoder().decodeLazy(inputStream)
            : inputStream;
        final archive = TarDecoder().decodeStream(tarInput, verify: true);
        validateDecodedArchiveSafe(
          archive,
          outputDirectoryPath: outPath,
          maxTotalBytes: maxSize,
        );
        await extractArchiveToDisk(
          archive,
          outPath,
          throwOnError: true,
          maxSize: maxSize,
        );
      } finally {
        inputStream.closeSync();
      }
    });
  }

  /// Extracts the [zipFile] to the [outputDirectory] directory in a separate
  /// isolate.
  Future<void> extractZip({
    required File zipFile,
    required Directory outputDirectory,
  }) => extractZipSafe(zipFile: zipFile, outputDirectory: outputDirectory);

  /// Validates and extracts a release supplement containing only regular files
  /// and directories. Every ZIP record is checked before extraction writes.
  Future<void> extractReleaseSupplement({
    required File zipFile,
    required Directory outputDirectory,
  }) async {
    await Isolate.run(() async {
      final input = InputFileStream(zipFile.path);
      try {
        final directory = const PortableZipNamespaceValidator(
          'Release supplement',
        ).readValidatedDirectory(input);
        final headers = {
          for (final header in directory.fileHeaders) header.filename: header,
        };
        // Decode the same open input that was validated, including local names.
        input.position = 0;
        final archive = ZipDecoder().decodeStream(input);
        for (final entry in archive) {
          final path = entry.name.replaceAll(r'\', '/');
          final outputPath = p.joinAll([
            outputDirectory.path,
            ...path.split('/'),
          ]);
          if (path.endsWith('/')) {
            await Directory(outputPath).create(recursive: true);
            continue;
          }
          // The generic archive extractor skips directories and suppresses
          // content write errors. Supplements must preserve both directories
          // and failures so the caller can remove any partial output.
          try {
            final bytes = const ReleaseSupplementValidator()
                .readValidatedContent(entry, headers[entry.name]!);
            final output = OutputFileStream(outputPath);
            try {
              output.writeBytes(bytes);
            } finally {
              await output.close();
            }
          } finally {
            // Drop one entry's decompressed buffer without closing the input
            // shared by the remaining entries.
            entry.clear();
          }
        }
      } finally {
        input.closeSync();
      }
    });
  }

  /// Returns the path to the directory containing the architecture-specific
  /// libraries for the given [flavor] (if provided). Will return null if no
  /// directory is found in the expected locations.
  /// Expected locations are:
  /// - `build/app/intermediates/stripped_native_libs/stripReleaseDebugSymbols/release/out/lib`
  /// - `build/app/intermediates/stripped_native_libs/strip{flavor}ReleaseDebugSymbols/{flavor}Release/out/lib`
  /// - `build/app/intermediates/stripped_native_libs/release/out/lib`
  /// - `build/app/intermediates/stripped_native_libs/{flavor}Release/out/lib`
  static Directory? androidArchsDirectory({
    required Directory projectRoot,
    String? flavor,
  }) {
    final releasePath = p.join(
      projectRoot.path,
      'build',
      'app',
      'intermediates',
      'stripped_native_libs',
      flavor != null ? '${flavor}Release' : 'release',
    );

    final String stripReleaseDebugSymbolsDirName;
    if (flavor != null) {
      // Capitalize the first letter of the flavor name.
      final flavorName =
          flavor.substring(0, 1).toUpperCase() + flavor.substring(1);
      stripReleaseDebugSymbolsDirName = 'strip${flavorName}ReleaseDebugSymbols';
    } else {
      stripReleaseDebugSymbolsDirName = 'stripReleaseDebugSymbols';
    }

    // An upgrade in the `com.android.application` Gradle plugin from 7.3.0 to
    // 8.3.0 introduced an extra directory layer named
    // "strip{flavor}ReleaseDebugSymbols". We check first for the new
    // directory and then fallback to the old one.
    //
    // See https://github.com/tony-cloud/shorebird/issues/1798
    final strippedSymbolsDir = Directory(
      p.join(releasePath, stripReleaseDebugSymbolsDirName),
    );

    final Directory archsDirectory;
    if (strippedSymbolsDir.existsSync()) {
      archsDirectory = Directory(p.join(strippedSymbolsDir.path, 'out', 'lib'));
    } else {
      // If the new path doesn't exist, fallback to the old path.
      archsDirectory = Directory(p.join(releasePath, 'out', 'lib'));
    }

    return archsDirectory.existsSync() ? archsDirectory : null;
  }

  /// Runs [action] with a directory laid out as `<arch>/libapp.so`,
  /// extracting each library from [aab] and falling back to AGP's stripped
  /// output when [aab] is unavailable or unreadable. [action] receives null
  /// when neither has a library.
  ///
  /// Libraries extracted from [aab] land in a temporary directory that is
  /// deleted once [action] completes, so [action] must not hold onto any path
  /// inside it.
  ///
  /// The AAB is the exact artifact installed on devices, so libraries
  /// extracted from it always match what ships and a patch diffed against
  /// them always applies. The stripped output under `stripped_native_libs`
  /// historically held the same bytes and was read directly, but Flutter 3.44
  /// (flutter/flutter#181275) handed `libapp.so` stripping to AGP, and the
  /// strip task can emit nothing — or leave stale output from a previous
  /// build — while the current library is still bundled into the AAB. See
  /// https://github.com/tony-cloud/shorebird/issues/3388. Reading the AAB
  /// first sidesteps the strip task entirely.
  ///
  /// Reading the unstripped `merged_native_libs` is deliberately NOT used as a
  /// fallback: in a normal stripping build those bytes differ from the
  /// library in the AAB, so a patch built against them would fail to link on
  /// device.
  static Future<T> withAndroidArchsDirectoryFromAab<T>({
    required Directory projectRoot,
    required Future<T> Function(Directory? archsDir) action,
    String? flavor,
    File? aab,
    bool requireAab = false,
  }) async {
    if (requireAab && (aab == null || !aab.existsSync())) {
      throw const FormatException(
        'Protocol 2 requires a final AAB; intermediate fallback is prohibited.',
      );
    }
    if (aab != null && aab.existsSync()) {
      final extracted = Directory.systemTemp.createTempSync(
        'shorebird_aab_libapps',
      );
      try {
        if (requireAab) {
          await extractAndroidLibappsFromAab(aab, into: extracted);
          if (!_containsLibapp(extracted)) {
            throw const FormatException(
              'Final AAB contains no native AOT libraries.',
            );
          }
          return await action(extracted);
        }
        if (await _tryExtractAndroidLibappsFromAab(aab, into: extracted)) {
          return await action(extracted);
        }
      } finally {
        extracted.deleteTemporarySync();
      }
    }
    return action(
      androidArchsDirectory(projectRoot: projectRoot, flavor: flavor),
    );
  }

  /// Extracts [aab]'s libraries into [into] and returns whether it holds a
  /// `libapp.so` for at least one architecture, logging why when it does not.
  static Future<bool> _tryExtractAndroidLibappsFromAab(
    File aab, {
    required Directory into,
  }) async {
    try {
      await extractAndroidLibappsFromAab(aab, into: into);
    } on Exception catch (error) {
      logger.detail(
        'Failed to extract libapp.so from ${aab.path} ($error); falling '
        'back to the stripped native libs.',
      );
      return false;
    }
    if (_containsLibapp(into)) return true;
    logger.detail(
      'No libapp.so entries found in ${aab.path}; falling back to the '
      'stripped native libs.',
    );
    return false;
  }

  /// Whether [archsDir] holds a `<arch>/libapp.so` for at least one
  /// architecture.
  static bool _containsLibapp(Directory archsDir) {
    if (!archsDir.existsSync()) return false;
    return archsDir.listSync().whereType<Directory>().any(
      (archDir) => File(p.join(archDir.path, 'libapp.so')).existsSync(),
    );
  }

  /// Extracts every `base/lib/<arch>/libapp.so` entry from [aab] into [into],
  /// laid out as `<arch>/libapp.so`. The extracted bytes are exactly those
  /// packaged into the AAB and installed on the device.
  ///
  /// The decode runs in a separate isolate to avoid blocking progress
  /// animations while reading a potentially large bundle.
  static Future<void> extractAndroidLibappsFromAab(
    File aab, {
    required Directory into,
  }) async {
    final aabPath = aab.path;
    final outPath = into.path;
    await Isolate.run(() {
      final libappEntry = RegExp(r'^base/lib/([^/]+)/libapp\.so$');
      final inputStream = InputFileStream(aabPath);
      // Verify each entry's checksum so a damaged bundle throws rather than
      // yielding a partial libapp.so.
      // Entry contents are decompressed lazily from the input stream, so only
      // close it once every libapp.so has been written out.
      try {
        final canonicalOut = p.canonicalize(outPath);
        final archive = ZipDecoder().decodeStream(inputStream, verify: true);
        for (final file in archive.files) {
          if (!file.isFile) continue;
          final match = libappEntry.firstMatch(file.name);
          if (match == null) continue;
          final arch = match.group(1)!;
          if (file.isSymbolicLink ||
              arch == '.' ||
              arch == '..' ||
              arch.contains(r'\') ||
              RegExp(r'[\x00-\x1f\x7f]').hasMatch(arch)) {
            throw ArchiveException('Archive contains an unsafe path.');
          }
          final targetPath = p.join(outPath, arch, 'libapp.so');
          if (!p.isWithin(canonicalOut, p.canonicalize(targetPath))) {
            throw ArchiveException('Archive contains an unsafe path.');
          }
          File(targetPath)
            ..createSync(recursive: true)
            ..writeAsBytesSync(file.content as List<int>);
        }
      } finally {
        inputStream.closeSync();
      }
    });
  }

  /// The names of the file entries in the zip archive [zip] (such as an
  /// .aab or an .aar). The entries [verify] accepts are decompressed and
  /// their checksums checked; no other entry is decompressed.
  ///
  /// Throws if [zip] can't be read as a zip archive, or an entry [verify]
  /// accepts is damaged.
  static Future<Set<String>> zipFileEntryNames(
    File zip, {
    bool Function(String name)? verify,
  }) {
    final zipPath = zip.path;
    return Isolate.run(() {
      final inputStream = InputFileStream(zipPath);
      try {
        // Verify the structure so a damaged archive throws instead of listing
        // only the entries before the damage.
        final archive = ZipDecoder().decodeStream(inputStream, verify: true);
        final names = <String>{};
        for (final file in archive.files) {
          if (!file.isFile) continue;
          if (verify != null && verify(file.name)) {
            // Decompressing an entry checks its checksum.
            file.writeContent(OutputMemoryStream());
          }
          names.add(file.name);
        }
        return names;
      } finally {
        inputStream.closeSync();
      }
    });
  }

  /// Writes the file entry [entry] of the zip archive [zip] to [into],
  /// checking its checksum.
  ///
  /// Throws a [FormatException] if [zip] has no such entry, and an exception
  /// if it can't be read.
  static Future<void> extractZipEntry(
    File zip, {
    required String entry,
    required File into,
  }) {
    final zipPath = zip.path;
    final outPath = into.path;
    return Isolate.run(() {
      final inputStream = InputFileStream(zipPath);
      try {
        final archive = ZipDecoder().decodeStream(inputStream, verify: true);
        final file = archive.files.firstWhereOrNull(
          (file) => file.isFile && file.name == entry,
        );
        if (file == null) {
          throw FormatException('$zipPath has no $entry');
        }
        File(outPath)
          ..createSync(recursive: true)
          ..writeAsBytesSync(file.content as List<int>);
      } finally {
        inputStream.closeSync();
      }
    });
  }

  /// When [aab] is readable but packages no `libapp.so` for any architecture,
  /// returns a diagnostic message explaining that the Android build dropped
  /// the Dart library before bundling. Returns null when [aab] does contain a
  /// `libapp.so`, when it cannot be read, or when it does not exist.
  ///
  /// libapp.so is the compiled Dart code. Without it Shorebird has nothing to
  /// release or diff against, and the resulting app would not run, so this is
  /// not a recoverable state. The common trigger is a custom Gradle setup that
  /// relocates build directories so the bundle task runs before libapp.so is
  /// written. See https://github.com/tony-cloud/shorebird/issues/3813.
  static Future<String?> describeMissingLibappInAab(File aab) async {
    if (!aab.existsSync()) return null;

    final int entryCount;
    final Map<String, List<String>> libsByArch;
    try {
      (entryCount, libsByArch) = await _nativeLibsInAabBaseModule(aab);
    }
    // The listing verifies the zip structure, so input that is not a zip or
    // has a damaged central directory throws here.
    on Exception {
      // Unreadable bundles are handled by the extraction fallback elsewhere.
      return null;
    }

    // A zip with no entries is not a real bundle, so don't claim libapp.so was
    // dropped. A real .aab always has many entries.
    if (entryCount == 0) return null;

    final hasLibapp = libsByArch.values.any(
      (libs) => libs.contains('libapp.so'),
    );
    if (hasLibapp) return null;

    final buffer = StringBuffer()
      ..writeln(
        'Your app bundle does not contain libapp.so for any architecture.',
      )
      ..writeln()
      ..writeln('Shorebird read the built .aab at ${aab.path}');
    if (libsByArch.isEmpty) {
      buffer.writeln('and found no native libraries under base/lib.');
    } else {
      buffer.writeln('and found these native libraries under base/lib');
      final archs = libsByArch.keys.toList()..sort();
      for (final arch in archs) {
        final libs = libsByArch[arch]!..sort();
        buffer.writeln('  $arch -> ${libs.join(', ')}');
      }
    }
    buffer
      ..writeln()
      ..writeln('''
libapp.so holds your compiled Dart code, so the Android build dropped it before
packaging the bundle. This is not something Shorebird can recover from, since
the shipped app itself would be missing its Dart code.

This is usually caused by a custom Android Gradle setup that relocates build
directories (for example setting layout.buildDirectory alongside
evaluationDependsOn(":app")), which can make the bundle task run before
libapp.so is written. Building a plain `flutter build appbundle` and inspecting
its base/lib for libapp.so will confirm whether the build is dropping it.''');
    return buffer.toString();
  }

  /// Returns the total number of file entries in [aab] along with the `.so`
  /// library file names packaged under the base module, grouped by
  /// architecture (`base/lib/<arch>/<name>.so`). Matches the path scheme used
  /// by [extractAndroidLibappsFromAab].
  static Future<(int, Map<String, List<String>>)> _nativeLibsInAabBaseModule(
    File aab,
  ) async {
    final aabPath = aab.path;
    return Isolate.run(() {
      final libEntry = RegExp(r'^base/lib/([^/]+)/([^/]+\.so)$');
      final inputStream = InputFileStream(aabPath);
      try {
        // Verify the structure so a damaged bundle throws instead of listing
        // only the entries before the damage. Names are read without
        // decompressing any entry.
        final archive = ZipDecoder().decodeStream(inputStream, verify: true);
        final result = <String, List<String>>{};
        var entryCount = 0;
        for (final file in archive.files) {
          if (!file.isFile) continue;
          entryCount++;
          final match = libEntry.firstMatch(file.name);
          if (match == null) continue;
          (result[match.group(1)!] ??= []).add(match.group(2)!);
        }
        return (entryCount, result);
      } finally {
        inputStream.closeSync();
      }
    });
  }

  /// The directory containing the compiled macOS .app file, if it exists.
  Directory? getMacOSAppDirectory({String? flavor}) {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot()!;

    final appDirectory = Directory(
      p.join(
        projectRoot.path,
        'build',
        'macos',
        'Build',
        'Products',
        flavor != null ? 'Release-$flavor' : 'Release',
      ),
    );

    if (!appDirectory.existsSync()) return null;

    return appDirectory
        .listSync()
        .whereType<Directory>()
        // Get the most recently modified app to handle cases where an app
        // may produce multiple apps with different names.
        // This still could grab the wrong app, if multiple `flutter` commands
        // are running in parallel or the clock is/was broken on the machine.
        // If either of those occurs in the wild we can check the contents of
        // the apps, but this should be good enough for now.
        .sorted(
          (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
        )
        .firstWhereOrNull((directory) => directory.path.endsWith('.app'));
  }

  /// Returns the .xcarchive directory generated by `flutter build ipa`. This
  /// was traditionally named `Runner.xcarchive`, but can now be renamed.
  Directory? getXcarchiveDirectory() {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot()!;
    final archiveDirectory = Directory(
      p.join(projectRoot.path, 'build', 'ios', 'archive'),
    );

    if (!archiveDirectory.existsSync()) return null;

    return archiveDirectory
        .listSync()
        .whereType<Directory>()
        // Get the most recently modified xcarchive to handle cases where an app
        // may produce multiple xcarchives with different names.
        // This still could grab the wrong ipa, if multiple `flutter` commands
        // are running in parallel or the clock is/was broken on the machine.
        // If either of those occurs in the wild we can check the contents of
        // the xcarchives, but this should be good enough for now.
        .sorted(
          (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
        )
        .firstWhereOrNull((directory) => directory.path.endsWith('.xcarchive'));
  }

  /// Returns the .app directory generated by `flutter build ipa`. This was
  /// traditionally named `Runner.app`, but can now be renamed.
  Directory? getIosAppDirectory({required Directory xcarchiveDirectory}) {
    final applicationsDirectory = Directory(
      p.join(xcarchiveDirectory.path, 'Products', 'Applications'),
    );

    if (!applicationsDirectory.existsSync()) {
      return null;
    }

    return applicationsDirectory
        .listSync()
        .whereType<Directory>()
        .firstWhereOrNull((directory) => directory.path.endsWith('.app'));
  }

  /// Returns the build/ subdirectory containing the compiled Linux bundle.
  Directory get linuxBundleDirectory {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot()!;
    return Directory(
      p.join(
        projectRoot.path,
        'build',
        'linux',
        DesktopArchitecture.directory(DesktopArchitecture.native('linux')),
        'release',
        'bundle',
      ),
    );
  }

  /// Returns the build/ subdirectory containing the compiled Windows exe:
  /// `build/windows/<arch>/runner/Release`, for the architecture Flutter
  /// builds on this machine ([DesktopArchitecture.native]).
  Directory getWindowsReleaseDirectory() {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot()!;
    return Directory(
      p.join(
        projectRoot.path,
        'build',
        'windows',
        DesktopArchitecture.directory(DesktopArchitecture.native('windows')),
        'runner',
        'Release',
      ),
    );
  }

  /// Returns the path to the .ipa file generated by `flutter build ipa`.
  ///
  /// Returns null if:
  ///  - there is no ipa build directory (build/ios/ipa)
  ///  - there is no .ipa file in the ipa build directory
  ///  - there is more than one .ipa file in the ipa build directory
  File? getIpa() {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot()!;
    final ipaBuildDirectory = Directory(
      p.join(projectRoot.path, 'build', 'ios', 'ipa'),
    );

    if (!ipaBuildDirectory.existsSync()) {
      logger.detail('No directory found at ${ipaBuildDirectory.path}');
      return null;
    }

    final ipaFiles = ipaBuildDirectory
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => p.extension(f.path) == '.ipa');

    if (ipaFiles.isEmpty) {
      logger.detail('No .ipa files found in ${ipaBuildDirectory.path}');
      return null;
    }

    if (ipaFiles.length > 1) {
      logger.detail(
        'More than one .ipa file found in ${ipaBuildDirectory.path}',
      );
      return null;
    }

    return ipaFiles.single;
  }

  /// Returns the shorebird release supplement directory for the given
  /// [platformSubdir] (e.g. 'ios', 'macos', 'android').
  ///
  /// If [create] is true, the directory is created if it doesn't exist.
  /// Returns null if the directory doesn't exist and [create] is false.
  Directory? getReleaseSupplementDirectory({
    required String platformSubdir,
    bool create = false,
  }) {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot();
    if (projectRoot == null) return null;
    final releaseSupplementDir = Directory(
      p.join(projectRoot.path, 'build', platformSubdir, 'shorebird'),
    );

    if (!releaseSupplementDir.existsSync()) {
      if (create) {
        releaseSupplementDir.createSync(recursive: true);
      } else {
        logger.detail(
          'No release supplements found at ${releaseSupplementDir.path}',
        );
        return null;
      }
    }

    return releaseSupplementDir;
  }

  /// Name of the App.xcframework generated by `shorebird release ios-framework`
  static const String appXcframeworkName = 'App.xcframework';

  /// Returns the [Directory] containing the App.xcframework generated by
  /// `shorebird release ios-framework` or
  /// `shorebird patch ios-framework`.
  Directory getAppXcframeworkDirectory() {
    final projectRoot = shorebirdEnv.getShorebirdProjectRoot()!;
    return Directory(
      p.join(projectRoot.path, 'build', 'ios', 'framework', 'Release'),
    );
  }

  /// The generated (bundled) shorebird.yaml in the device slice of the
  /// App.xcframework that `flutter build ios-framework` built, or null if it
  /// has none.
  String? readAppXcframeworkShorebirdYaml() {
    final file = File(
      p.join(
        getAppXcframeworkDirectory().path,
        appXcframeworkName,
        'ios-arm64',
        'App.framework',
        'flutter_assets',
        'shorebird.yaml',
      ),
    );
    return file.existsSync() ? file.readAsStringSync() : null;
  }
}
