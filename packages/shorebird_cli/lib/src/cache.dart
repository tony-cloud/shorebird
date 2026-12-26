import 'dart:ffi' show Abi;
import 'dart:io' hide Platform;

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:platform/platform.dart';
import 'package:retry/retry.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/abi.dart';
import 'package:shorebird_cli/src/artifact_builder/shorebird_tracer.dart';
import 'package:shorebird_cli/src/artifact_manager.dart';
import 'package:shorebird_cli/src/cache_pruning.dart';
import 'package:shorebird_cli/src/checksum_checker.dart';
import 'package:shorebird_cli/src/extensions/directory.dart';
import 'package:shorebird_cli/src/flutter_download_access.dart';
import 'package:shorebird_cli/src/flutter_version_constraints.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/pinned_checksums.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/platform/desktop_architecture.dart';
import 'package:shorebird_cli/src/platform/platform.dart' show Arch;
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_artifacts.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/shorebird_flutter.dart';
import 'package:shorebird_cli/src/shorebird_process.dart';

/// {@template cache_update_failure}
/// Thrown when a cache update fails.
/// This can occur if the artifact is unreachable or
/// if the download is interrupted.
/// {@endtemplate}
class CacheUpdateFailure implements Exception {
  /// {@macro cache_update_failure}
  const CacheUpdateFailure(this.message, {this.retryable = true});

  /// The error message.
  final String message;

  /// Whether another attempt could succeed. False for a definitive answer
  /// such as HTTP 404, so the CLI fails at once instead of backing off.
  final bool retryable;

  @override
  String toString() => 'CacheUpdateFailure: $message';
}

/// A reference to a [Cache] instance.
final cacheRef = create(Cache.new);

/// The [Cache] instance available in the current zone.
Cache get cache => read(cacheRef);

/// {@template cache}
/// A class that manages the artifacts cached by Shorebird.
/// This class handles fetching and unpacking artifacts from various sources.
///
/// To access specific artifacts, it's generally recommended to use
/// [ShorebirdArtifacts] since uses the current Shorebird environment.
/// {@endtemplate}
class Cache {
  /// {@macro cache}
  Cache() {
    registerArtifact(PatchArtifact(cache: this, platform: platform));
    registerArtifact(BundleToolArtifact(cache: this, platform: platform));
    if (legacyAotToolsEnabled) {
      registerArtifact(AotToolsArtifact(cache: this, platform: platform));
    }
    if (platform.isMacOS) {
      for (final targetArch in AnalyzeSnapshotMacosArtifact.targetArchs) {
        registerArtifact(
          AnalyzeSnapshotMacosArtifact(
            cache: this,
            platform: platform,
            targetArch: targetArch,
          ),
        );
      }
    }
  }

  /// Environment variable that enables the legacy closed aot-tools download.
  static const legacyAotToolsEnvironmentVariable =
      'SHOREBIRD_ENABLE_LEGACY_AOT_TOOLS';

  /// Whether to download legacy `aot-tools.dill`.
  ///
  /// The open iOS App Store-safe path uses Dart bytecode interpreter artifacts
  /// and must not fetch Shorebird's closed native-AOT linker artifact by
  /// default. Developers can opt in when validating the old native-AOT route.
  bool get legacyAotToolsEnabled {
    final value = platform.environment[legacyAotToolsEnvironmentVariable]
        ?.trim()
        .toLowerCase();
    return value == '1' || value == 'true' || value == 'yes';
  }

  /// Register a new [CachedArtifact] with the cache.
  void registerArtifact(CachedArtifact artifact) => _artifacts.add(artifact);

  /// Attempts per artifact download before the CLI gives up.
  static const maxUpdateAttempts = 5;

  /// The first delay between download attempts, doubled after each one (with
  /// 25% jitter), so a transient CDN outage such as a 504 gets about
  /// 1 + 2 + 4 + 8 = 15 seconds to clear, bounded by [maxUpdateAttempts].
  static const defaultRetryDelayFactor = Duration(seconds: 1);

  /// Update every artifact the CLI needs eagerly, skipping on-demand ones
  /// (see [CachedArtifact.onDemand] and [ensure]): a Linux desktop release
  /// never downloads bundletool.
  ///
  /// [retryDelayFactor] is the first delay between attempts, which doubles
  /// after every attempt (see [defaultRetryDelayFactor]). Settable for
  /// testing.
  Future<void> updateAll([
    Duration retryDelayFactor = defaultRetryDelayFactor,
  ]) async {
    // Traced as a whole rather than per-artifact: the individual
    // downloads already show up as `network` spans, and what the summary
    // needs here is the total cold-cache cost including validation,
    // extraction and retries. Callers invoke this more than once per
    // command; the later calls no-op and contribute ~0ms.
    await shorebirdTracer.setupSpan(
      phase: SetupPhase.shorebirdCache,
      body: () async {
        for (final artifact in _artifacts) {
          if (artifact.onDemand || artifact._requiresSignedResolution) {
            continue;
          }
          await _ensure(artifact, retryDelayFactor);
        }
      },
    );
  }

  /// Downloads the on-demand artifact named [fileName] (for example
  /// `bundletool.jar`) when it is missing or invalid, so only a command that
  /// runs it pays for the download.
  Future<void> ensure(
    String fileName, [
    Duration retryDelayFactor = defaultRetryDelayFactor,
  ]) async {
    final artifacts = _artifacts.where((a) => a.fileName == fileName).toList();
    if (artifacts.isEmpty) {
      throw ArgumentError.value(
        fileName,
        'fileName',
        'no such cached artifact',
      );
    }
    await shorebirdTracer.setupSpan(
      phase: SetupPhase.shorebirdCache,
      body: () async {
        for (final artifact in artifacts) {
          await _ensure(artifact, retryDelayFactor);
        }
      },
    );
  }

  Future<void> _ensure(CachedArtifact artifact, Duration delayFactor) async {
    if (!await artifact.isValid()) {
      await retry(
        artifact.update,
        maxAttempts: maxUpdateAttempts,
        delayFactor: delayFactor,
        retryIf: (e) => e is! CacheUpdateFailure || e.retryable,
        onRetry: (e) {
          logger
            ..detail('Failed to update ${artifact.fileName}, retrying...')
            ..detail(e.toString());
        },
      );
    }
    _markRevisionUsed(artifact);
  }

  /// Records the use of [artifact]'s per-engine-revision directory, if it
  /// has one, so [pruneUnusedArtifacts] keeps it.
  void _markRevisionUsed(CachedArtifact artifact) {
    final directory = artifact.file.parent;
    if (!revisionDirectoryPattern.hasMatch(p.basename(directory.path))) return;
    if (directory.existsSync()) markUsed(directory);
  }

  /// Removes per-engine-revision artifact directories (for example
  /// `bin/cache/artifacts/aot-tools/<engine revision>`) that have not been
  /// used within [unusedCacheMaxAge], and returns the paths removed.
  ///
  /// Never removes the pinned Flutter's engine revision, and records it as
  /// used, so it gets the full [unusedCacheMaxAge] once it stops being
  /// pinned. Reads the pin from [shorebirdEnv], so call this outside any
  /// `flutterRevisionOverride` scope. Does nothing when the pinned engine
  /// revision cannot be read, since it cannot then be protected.
  ///
  /// Artifacts that live directly in their artifact directory (`patch`,
  /// `bundletool`) are replaced in place on update and are never pruned. A
  /// partially deleted revision directory fails [CachedArtifact.isValid] and
  /// is downloaded again on its next use.
  List<String> pruneUnusedArtifacts() {
    final artifactsDirectory = shorebirdArtifactsDirectory;
    if (!artifactsDirectory.existsSync()) return const [];

    final String pinned;
    try {
      pinned = shorebirdEnv.shorebirdEngineRevision;
    } on CacheCorruptedException catch (error) {
      logger.detail('Not pruning artifacts: $error');
      return const [];
    }

    final removed = <String>[];
    for (final artifactDirectory
        in artifactsDirectory.listSync().whereType<Directory>()) {
      for (final revisionDirectory
          in artifactDirectory.listSync().whereType<Directory>()) {
        if (p.basename(revisionDirectory.path) == pinned) {
          markUsed(revisionDirectory);
          continue;
        }
        if (!isUnusedRevisionDirectory(revisionDirectory)) continue;
        if (deleteIgnoringErrors(revisionDirectory)) {
          removed.add(revisionDirectory.path);
        }
      }
    }
    return removed;
  }

  static final _unsafeSegmentChars = RegExp(r'[\x00-\x1f\x7f/\\]');

  static Directory _safeChildDirectory(
    Directory parent,
    String segment, {
    required String label,
  }) {
    if (segment.isEmpty ||
        segment == '.' ||
        segment == '..' ||
        _unsafeSegmentChars.hasMatch(segment) ||
        RegExp('^[A-Za-z]:').hasMatch(segment)) {
      throw FormatException('Invalid $label.');
    }
    final candidate = Directory(p.join(parent.path, segment));
    final canonicalParent = p.canonicalize(parent.path);
    final canonicalCandidate = p.canonicalize(candidate.path);
    if (!p.isWithin(canonicalParent, canonicalCandidate)) {
      throw FormatException('Invalid $label.');
    }
    return candidate;
  }

  /// Get a named directory from with the cache's artifact directory;
  /// for example, `foo` would return `bin/cache/artifacts/foo`.
  Directory getArtifactDirectory(String name) {
    return _safeChildDirectory(
      shorebirdArtifactsDirectory,
      p.withoutExtension(name),
      label: 'artifact directory name',
    );
  }

  /// Get a named directory from with the cache's preview directory;
  /// for example, `foo` would return `bin/cache/previews/foo`.
  Directory getPreviewDirectory(String name) {
    return _safeChildDirectory(
      shorebirdPreviewsDirectory,
      p.withoutExtension(name),
      label: 'preview directory name',
    );
  }

  /// Suffix of the marker recording when a cached preview artifact was last
  /// used.
  ///
  /// The marker sits beside the artifact rather than inside it: an extra file
  /// in an `.app` bundle's root would break its code signature.
  static const previewLastUsedSuffix = '.shorebird_last_used';

  /// Prefix of private working directories for an extracted preview.
  /// Normal pruning leaves them alone because another CLI may be using them.
  static const previewStagingPrefix = '.shorebird-preview-';

  /// Records that the preview artifact at [artifactPath] was used just now.
  void markPreviewUsed(String artifactPath) =>
      touchStamp(File('$artifactPath$previewLastUsedSuffix'));

  /// The most previews [pruneUnusedPreviews] keeps, however recently used.
  static const maxCachedPreviews = 10;

  /// Removes cached previews (`bin/cache/previews/<app>/<artifact>`) beyond
  /// the [maxCachedPreviews] most recently used, any not used within
  /// [unusedCacheMaxAge], and stale staging directories left behind by runs
  /// that stopped, and returns the paths removed.
  ///
  /// A preview is every artifact sharing a name up to its extension, see
  /// [_previewName], so an Android release's `.aab` and the `.apks` built
  /// from it count once. Also
  /// removes markers whose artifact is gone and app directories left empty.
  /// A pruned preview is downloaded again on its next run.
  List<String> pruneUnusedPreviews() {
    final previewsDirectory = shorebirdPreviewsDirectory;
    if (!previewsDirectory.existsSync()) return const [];
    return withPreviewCacheLock(
      previewsDirectory,
      () => _prunePreviews(previewsDirectory),
    );
  }

  List<String> _prunePreviews(Directory previewsDirectory) {
    final appDirectories = previewsDirectory
        .listSync()
        .whereType<Directory>()
        .toList();

    final downloadCutoff = clock.now().subtract(releaseArtifactDownloadMaxAge);
    final removed = <String>[];
    final previews = <String, List<FileSystemEntity>>{};
    for (final appDirectory in appDirectories) {
      for (final artifact in appDirectory.listSync()) {
        if (artifact.path.endsWith(previewLastUsedSuffix) ||
            p.basename(artifact.path).startsWith(previewStagingPrefix)) {
          continue;
        }
        if (p
            .basename(artifact.path)
            .startsWith(
              releaseArtifactDownloadPrefix,
            )) {
          if (!artifact.statSync().modified.isAfter(downloadCutoff) &&
              deleteIgnoringErrors(artifact)) {
            removed.add(artifact.path);
          }
          continue;
        }
        previews
            .putIfAbsent(_previewName(artifact.path), () => [])
            .add(artifact);
      }
    }

    DateTime lastUsedOf(List<FileSystemEntity> artifacts) => artifacts
        .map(
          (artifact) => stampedTime(
            stamp: File('${artifact.path}$previewLastUsedSuffix'),
            fallback: artifact,
          ),
        )
        .reduce((a, b) => a.isAfter(b) ? a : b);

    final byRecency = [
      for (final artifacts in previews.values)
        (artifacts: artifacts, lastUsed: lastUsedOf(artifacts)),
    ]..sort((a, b) => b.lastUsed.compareTo(a.lastUsed));

    for (final (index, preview) in byRecency.indexed) {
      if (index < maxCachedPreviews && !isUnusedSince(preview.lastUsed)) {
        continue;
      }
      for (final artifact in preview.artifacts) {
        if (deleteIgnoringErrors(artifact)) removed.add(artifact.path);
      }
    }

    for (final appDirectory in appDirectories) {
      for (final stamp in appDirectory.listSync().whereType<File>()) {
        if (!stamp.path.endsWith(previewLastUsedSuffix)) continue;
        final artifactPath = stamp.path.substring(
          0,
          stamp.path.length - previewLastUsedSuffix.length,
        );
        if (FileSystemEntity.typeSync(artifactPath) ==
            FileSystemEntityType.notFound) {
          deleteIgnoringErrors(stamp);
        }
      }
      if (appDirectory.listSync().isEmpty) {
        deleteIgnoringErrors(appDirectory, recursive: false);
      }
    }
    return removed;
  }

  /// The preview a cached artifact at [path] belongs to: its path without the
  /// file extension, if it has one.
  ///
  /// Names are `<platform>_<version>_<artifact id>[.<extension>]`, and the
  /// version has dots of its own, so `linux_1.0.0_42` has no extension to
  /// strip. Only a purely alphabetic suffix (`.aab`, `.apks`, `.app`, `.exe`)
  /// is one.
  static String _previewName(String path) {
    final extension = p.extension(path);
    return _previewExtension.hasMatch(extension)
        ? path.substring(0, path.length - extension.length)
        : path;
  }

  static final _previewExtension = RegExp(r'^\.[a-z]+$');

  /// The Shorebird cache directory.
  static Directory get shorebirdCacheDirectory {
    final appleState = shorebirdEnv.appleBuildState;
    if (appleState != null) {
      return Directory(p.join(appleState.path, 'cli'));
    }
    return Directory(p.join(shorebirdEnv.shorebirdRoot.path, 'bin', 'cache'));
  }

  /// The Shorebird cached previews directory.
  static Directory get shorebirdPreviewsDirectory {
    return Directory(p.join(shorebirdCacheDirectory.path, 'previews'));
  }

  /// The Shorebird cached artifacts directory.
  static Directory get shorebirdArtifactsDirectory {
    return Directory(p.join(shorebirdCacheDirectory.path, 'artifacts'));
  }

  /// Where release artifacts downloaded by `shorebird patch` are kept between
  /// runs (see [ArtifactManager.downloadReleaseArtifact]).
  static Directory get shorebirdReleaseArtifactsDirectory {
    return Directory(p.join(shorebirdCacheDirectory.path, 'release_artifacts'));
  }

  /// Prefix of the temporary directory each release artifact download is
  /// written to before it moves into place.
  static const releaseArtifactDownloadPrefix = 'download-';

  /// How long a release artifact download's temporary directory is kept. One
  /// older than this was left by a run that stopped mid-download.
  static const releaseArtifactDownloadMaxAge = Duration(days: 1);

  /// Removes cached release artifacts not used within [unusedCacheMaxAge],
  /// and downloads left behind by runs that stopped, and returns the paths
  /// removed. A pruned release artifact is downloaded again by the next patch
  /// that needs it.
  List<String> pruneUnusedReleaseArtifacts() {
    final directory = shorebirdReleaseArtifactsDirectory;
    if (!directory.existsSync()) return const [];
    final downloadCutoff = clock.now().subtract(releaseArtifactDownloadMaxAge);
    final removed = <String>[];
    // Removing another run's download directory breaks the rule that only
    // the function that created a temporary directory deletes it, but a run
    // that stopped mid-download leaves one behind with nobody to delete it,
    // and a live download is never this old.
    for (final entry in directory.listSync()) {
      final modified = entry.statSync().modified;
      final isStale =
          p.basename(entry.path).startsWith(releaseArtifactDownloadPrefix)
          ? !modified.isAfter(downloadCutoff)
          : isUnusedSince(modified);
      if (isStale && deleteIgnoringErrors(entry)) removed.add(entry.path);
    }
    return removed;
  }

  final List<CachedArtifact> _artifacts = [];

  /// Default local root for open Shorebird CLI-managed binary artifacts.
  static const defaultArtifactBaseUrl = 'http://localhost:8080/artifacts';

  /// The storage base url.
  String get storageBaseUrl =>
      platform.environment['SHOREBIRD_STORAGE_BASE_URL'] ??
      defaultArtifactBaseUrl;

  /// The storage bucket host.
  String get storageBucket =>
      platform.environment['SHOREBIRD_STORAGE_BUCKET'] ?? '';

  /// The root URL for Shorebird CLI-managed binary artifacts.
  ///
  /// Defaults to a local open artifact mirror. Deployments can set
  /// `SHOREBIRD_ARTIFACT_BASE_URL` to host the same `/shorebird/<engine
  /// revision>/...` layout at a public URL.
  String get artifactBaseUrl {
    final override = platform.environment['SHOREBIRD_ARTIFACT_BASE_URL'];
    if (override != null && override.trim().isNotEmpty) {
      return _trimTrailingSlash(override.trim());
    }

    final bucket = storageBucket.trim();
    final base = _trimTrailingSlash(storageBaseUrl.trim());
    if (bucket.isEmpty) return base;
    return '$base/${_trimSlashes(bucket)}';
  }

  /// Where the Shorebird tools for the current engine revision are
  /// downloaded from: `shorebird/<engine revision>/` under
  /// [artifactBaseUrl].
  String get shorebirdToolsBaseUrl =>
      '$artifactBaseUrl/shorebird/${shorebirdEnv.shorebirdEngineRevision}';

  /// Clear the cache.
  Future<void> clear() async {
    final cacheDir = shorebirdCacheDirectory;
    if (cacheDir.existsSync()) {
      await cacheDir.delete(recursive: true);
    }
  }

  /// Returns the full URL for a Shorebird artifact stored under the current
  /// engine revision.
  String shorebirdArtifactUrl(String fileName) {
    return '$artifactBaseUrl/shorebird/${shorebirdEnv.shorebirdEngineRevision}/$fileName';
  }

  String _trimTrailingSlash(String value) {
    var trimmed = value;
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  String _trimSlashes(String value) {
    var trimmed = value;
    while (trimmed.startsWith('/')) {
      trimmed = trimmed.substring(1);
    }
    return _trimTrailingSlash(trimmed);
  }
}

/// {@template cached_artifact}
/// An artifact which is cached by Shorebird.
/// {@endtemplate}
abstract class CachedArtifact {
  /// {@macro cached_artifact}
  CachedArtifact({required this.cache, required this.platform});

  /// The cache instance to use.
  final Cache cache;

  /// The platform to use.
  final NativePlatform platform;

  /// The on-disk name of the artifact.
  String get fileName;

  /// Should the artifact be marked executable.
  bool get isExecutable;

  /// The URL from which the artifact can be downloaded. Returned as a
  /// future so subclasses can resolve runtime context (e.g. the active
  /// Flutter version) before deciding which artifact to fetch.
  Future<String> get storageUrl;

  /// Whether the artifact is required for Shorebird to function.
  /// If we fail to fetch it we will exit with an error.
  bool get required => true;

  /// Whether only the commands that use this artifact download it (through
  /// [Cache.ensure]) rather than every [Cache.updateAll].
  bool get onDemand => false;

  bool get _legacyShorebirdTool => false;

  // Hardened tools are verified and materialized by the pinned Flutter
  // resolver when used. The CLI's development cache does not own those files.
  bool get _requiresSignedResolution =>
      _legacyShorebirdTool && toolchainSecurity.profile.isHardened;

  /// The SHA256 checksum of the artifact binary.
  ///
  /// When null, the checksum is not verified and the downloaded artifact
  /// is assumed to be correct. Separately, [update] checks a download against
  /// the checksum the Flutter checkout pins for its URL, if any (see
  /// [pinnedChecksumFor]).
  String? get checksum;

  /// Extract the artifact from the provided [stream] to the [outputPath].
  Future<void> extractArtifact(http.ByteStream stream, String outputPath) {
    final file = File(p.join(outputPath, fileName))
      ..createSync(recursive: true);
    return stream.pipe(file.openWrite());
  }

  /// The artifact file on disk.
  File get file =>
      File(p.join(cache.getArtifactDirectory(fileName).path, fileName));

  /// Used to validate that the artifact was fully downloaded and extracted.
  File get stampFile => File('${file.path}.stamp');

  /// Maximum bytes allowed when downloading a cached artifact.
  static const maxDownloadBytes =
      ArtifactManager.defaultMaxReleaseArtifactBytes;

  static const _maxRedirects = 5;

  /// Whether the artifact is valid (has a matching checksum).
  Future<bool> isValid() async {
    if (_requiresSignedResolution ||
        FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        FileSystemEntity.typeSync(stampFile.path, followLinks: false) !=
            FileSystemEntityType.file) {
      return false;
    }

    if (checksum == null) {
      logger.detail(
        '''No checksum provided for $fileName, skipping file corruption validation''',
      );
      return true;
    }

    return checksumChecker.checkFile(file, checksum!);
  }

  /// Sends a GET request for [initialUri], manually following redirects up to
  /// [_maxRedirects] hops while refusing HTTPS -> HTTP downgrades, invalid
  /// schemes, or credentials embedded in redirect targets.
  Future<http.StreamedResponse> _sendDownloadRequest(
    Uri initialUri,
    String displayUrl,
  ) async {
    var currentUri = initialUri;
    for (var redirects = 0; ; redirects++) {
      final request = http.Request('GET', currentUri)..followRedirects = false;
      // Check each hop independently. The storage redirect may leave the
      // download host, and a mirror must never receive an LTS credential.
      final audience = flutterDownloadAccess.downloadTokenAudience;
      if (audience != null && currentUri.toString().startsWith('$audience/')) {
        if (flutterDownloadAccess.token case final token?) {
          request.headers[HttpHeaders.authorizationHeader] = 'Bearer $token';
        }
      }
      final http.StreamedResponse response;
      try {
        response = await httpClient.send(request);
      } catch (error) {
        throw CacheUpdateFailure('''
Failed to download $fileName: $error
If you're behind a firewall/proxy, please, make sure shorebird_cli is
allowed to access $displayUrl.''');
      }

      const redirectStatuses = {
        HttpStatus.movedPermanently,
        HttpStatus.found,
        HttpStatus.seeOther,
        HttpStatus.temporaryRedirect,
        HttpStatus.permanentRedirect,
      };
      final location = response.headers[HttpHeaders.locationHeader];
      if (!redirectStatuses.contains(response.statusCode) ||
          location == null ||
          location.isEmpty) {
        return response;
      }

      await response.stream.listen(null).cancel();
      if (redirects >= _maxRedirects) {
        throw CacheUpdateFailure(
          'Failed to download $fileName: too many redirects.',
          retryable: false,
        );
      }
      final nextUri = Uri.tryParse(location);
      if (nextUri == null) {
        throw CacheUpdateFailure(
          'Failed to download $fileName: invalid redirect location.',
          retryable: false,
        );
      }
      final resolved = currentUri.resolveUri(nextUri);
      final isDowngrade =
          currentUri.scheme == 'https' && resolved.scheme != 'https';
      final isAllowedScheme =
          resolved.scheme == 'https' || resolved.scheme == 'http';
      if (!isAllowedScheme ||
          isDowngrade ||
          !resolved.hasAuthority ||
          resolved.host.isEmpty ||
          resolved.authority.contains('@')) {
        throw CacheUpdateFailure(
          'Failed to download $fileName: refused insecure redirect.',
          retryable: false,
        );
      }
      currentUri = resolved;
    }
  }

  http.ByteStream _boundedByteStream(
    http.ByteStream source, {
    required int maxBytes,
  }) {
    var total = 0;
    return http.ByteStream(
      source.map((chunk) {
        if (chunk.length > maxBytes - total) {
          throw CacheUpdateFailure(
            'Failed to download $fileName: artifact exceeded maximum allowed '
            'size of $maxBytes bytes.',
            retryable: false,
          );
        }
        total += chunk.length;
        return chunk;
      }),
    );
  }

  void _publishStagedDirectory(
    Directory stagingDirectory,
    Directory artifactDirectory,
  ) {
    artifactDirectory.createSync(recursive: true);
    for (final entity in stagingDirectory.listSync(followLinks: false)) {
      final targetPath = p.join(
        artifactDirectory.path,
        p.basename(entity.path),
      );
      final existingType = FileSystemEntity.typeSync(
        targetPath,
        followLinks: false,
      );
      if (existingType == FileSystemEntityType.file) {
        File(targetPath).deleteSync();
      } else if (existingType == FileSystemEntityType.link) {
        Link(targetPath).deleteSync();
      } else if (existingType == FileSystemEntityType.directory) {
        Directory(targetPath).deleteSync(recursive: true);
      }
      entity.renameSync(targetPath);
    }
  }

  /// Re-fetch the artifact from the storage URL.
  Future<void> update() async {
    if (_requiresSignedResolution) {
      throw CacheUpdateFailure(
        'Resolve $fileName through the pinned Flutter tool.',
        retryable: false,
      );
    }

    // Clear any existing artifact files.
    await _delete();

    final updateProgress = logger.progress('Downloading $fileName...');

    final url = await storageUrl;
    // Looked up before the request, so a damaged list fails without one.
    final PinnedChecksum? pinned;
    try {
      pinned = _legacyShorebirdTool
          ? pinnedChecksumFor(url, baseUrl: cache.artifactBaseUrl)
          : null;
    } catch (_) {
      updateProgress.fail();
      rethrow;
    }
    final http.StreamedResponse response;
    try {
      response = await _sendDownloadRequest(Uri.parse(url), url);
    } catch (_) {
      updateProgress.fail();
      rethrow;
    }

    if (response.statusCode != HttpStatus.ok) {
      await response.stream.listen(null).cancel();
      if (!required && response.statusCode == HttpStatus.notFound) {
        logger.detail(
          '[cache] optional artifact: "$fileName" was not found, skipping...',
        );
        updateProgress.cancel();
        return;
      }

      updateProgress.fail();
      final status = response.statusCode;
      throw CacheUpdateFailure(
        '''Failed to download $fileName from $url: $status ${response.reasonPhrase}''',
        // Server errors, timeouts and rate limits are transient; any other
        // status is the server's definitive answer.
        retryable:
            status >= 500 ||
            status == HttpStatus.requestTimeout ||
            status == HttpStatus.tooManyRequests,
      );
    }

    final contentLength = response.contentLength;
    if (contentLength != null && contentLength > maxDownloadBytes) {
      await response.stream.listen(null).cancel();
      updateProgress.fail();
      throw CacheUpdateFailure(
        'Failed to download $fileName: artifact exceeded maximum allowed size '
        'of $maxDownloadBytes bytes.',
        retryable: false,
      );
    }

    updateProgress.complete();

    final extractProgress = logger.progress('Extracting $fileName...');
    final artifactDirectory = Directory(p.dirname(file.path));
    Directory? downloadDirectory;
    Directory? stagingDirectory;
    try {
      var stream = _boundedByteStream(
        response.stream,
        maxBytes: maxDownloadBytes,
      );
      if (pinned != null) {
        // Check the bytes as served (for the patch tool, the zip) before
        // extracting any of them.
        final directory = downloadDirectory = Directory.systemTemp
            .createTempSync();
        final download = File(p.join(directory.path, 'download'));
        await stream.pipe(download.openWrite());
        if (!checksumChecker.checkFile(download, pinned.sha256)) {
          throw CacheUpdateFailure(
            '''Failed to download $fileName from $url: checksum mismatch. ${pinned.source.path} pins ${pinned.path} to sha256 ${pinned.sha256}.''',
          );
        }
        stream = http.ByteStream(download.openRead());
      }
      artifactDirectory.parent.createSync(recursive: true);
      stagingDirectory = artifactDirectory.parent.createTempSync(
        '.shorebird-cache-stage-',
      );
      await extractArtifact(stream, stagingDirectory.path);

      final stagedFile = File(p.join(stagingDirectory.path, fileName));
      final expectedChecksum = checksum;
      if (expectedChecksum == null) {
        logger.detail(
          '''No checksum provided for $fileName, skipping file corruption validation''',
        );
      } else if (!checksumChecker.checkFile(stagedFile, expectedChecksum)) {
        throw CacheUpdateFailure(
          '''Failed to download $fileName from $url: checksum mismatch''',
        );
      }

      if (!platform.isWindows && isExecutable) {
        final result = await process.start('chmod', ['+x', stagedFile.path]);
        final exitCode = await result.exitCode;
        if (exitCode != 0) {
          extractProgress.fail('Failed to make $fileName executable');
          // Staging directory is deleted in finally; no stamp or partial file
          // is left behind.
          throw CacheUpdateFailure(
            '''Failed to make $fileName executable: chmod exited with code $exitCode''',
          );
        }
      }

      _publishStagedDirectory(stagingDirectory, artifactDirectory);
    } catch (error) {
      if (error is! CacheUpdateFailure ||
          !error.message.startsWith('Failed to make $fileName executable')) {
        extractProgress.fail();
      }
      rethrow;
    } finally {
      downloadDirectory?.deleteTemporarySync();
      stagingDirectory?.deleteTemporarySync();
    }

    extractProgress.complete();
    _writeStampFile();
  }

  // Writes a 0-byte file to indicate that the artifact was successfully
  // installed.
  void _writeStampFile() {
    stampFile.createSync(recursive: true);
  }

  Future<void> _delete() async {
    if (file.existsSync()) {
      await file.delete();
    }

    if (stampFile.existsSync()) {
      await stampFile.delete();
    }
  }
}

/// {@template aot_tools_artifact}
/// The legacy closed aot_tools.dill artifact.
///
/// This is not part of the default open-source cache. It is available only
/// when [Cache.legacyAotToolsEnvironmentVariable] is set for development-only
/// native-AOT validation.
/// {@endtemplate}
class AotToolsArtifact extends CachedArtifact {
  /// {@macro aot_tools_artifact}
  AotToolsArtifact({required super.cache, required super.platform});

  @override
  bool get _legacyShorebirdTool => true;

  @override
  String get fileName => 'aot-tools.dill';

  @override
  bool get isExecutable => false;

  /// The aot-tools are only available for revisions that support mixed-mode.
  @override
  bool get required => false;

  @override
  File get file => File(
    p.join(
      cache.getArtifactDirectory(fileName).path,
      shorebirdEnv.shorebirdEngineRevision,
      fileName,
    ),
  );

  @override
  Future<String> get storageUrl async =>
      '${cache.shorebirdToolsBaseUrl}/$fileName';

  @override
  String? get checksum => null;
}

/// {@template analyze_snapshot_macos_artifact}
/// The macOS analyze_snapshot executable for one target architecture.
/// Used to extract the Dart snapshot regions of a macOS release, which macOS
/// patches are diffed against.
/// {@endtemplate}
class AnalyzeSnapshotMacosArtifact extends CachedArtifact {
  /// {@macro analyze_snapshot_macos_artifact}
  AnalyzeSnapshotMacosArtifact({
    required super.cache,
    required super.platform,
    required this.targetArch,
  });

  @override
  bool get _legacyShorebirdTool => true;

  /// The target architectures with a published analyze_snapshot.
  static const targetArchs = ['arm64', 'x64'];

  /// The architecture of the snapshots this executable reads.
  final String targetArch;

  /// The artifact name for the given [targetArch].
  static String fileNameFor(String targetArch) =>
      'analyze-snapshot-macos-$targetArch';

  @override
  String get fileName => fileNameFor(targetArch);

  @override
  bool get isExecutable => true;

  /// Only published for engines whose updater patches macOS against the Dart
  /// snapshot regions rather than the whole App binary.
  @override
  bool get required => false;

  @override
  File get file => File(
    p.join(
      cache.getArtifactDirectory(fileName).path,
      shorebirdEnv.shorebirdEngineRevision,
      fileName,
    ),
  );

  @override
  Future<String> get storageUrl async =>
      '${cache.shorebirdToolsBaseUrl}/$fileName';

  @override
  String? get checksum => null;
}

/// {@template patch_artifact}
/// The patch artifact which is used to apply binary patches.
/// {@endtemplate}
class PatchArtifact extends CachedArtifact {
  /// {@macro patch_artifact}
  PatchArtifact({required super.cache, required super.platform});

  @override
  bool get _legacyShorebirdTool => true;

  @override
  String get fileName => this.platform.isWindows ? 'patch.exe' : 'patch';

  // Keep native ARM64 host tools separate from older x64 installations.
  bool get _nativeDesktopArm64 =>
      (this.platform.isLinux || this.platform.isWindows) &&
      DesktopArchitecture.native(this.platform.operatingSystem) == Arch.arm64;

  @override
  File get file => _nativeDesktopArm64
      ? File(
          p.join(
            this.cache.getArtifactDirectory(fileName).path,
            '${this.platform.operatingSystem}-arm64',
            fileName,
          ),
        )
      : super.file;

  @override
  Future<bool> isValid() async {
    if (!await super.isValid()) return false;
    if (_nativeDesktopArm64) {
      try {
        DesktopArchitecture.validateBinary(
          file,
          Arch.arm64,
          portableExecutable: this.platform.isWindows,
        );
      } on FormatException {
        return false;
      }
    }
    return true;
  }

  @override
  bool get isExecutable => true;

  @override
  Future<void> extractArtifact(
    http.ByteStream stream,
    String outputPath,
  ) async {
    final tempDir = Directory.systemTemp.createTempSync();
    try {
      final artifactPath = p.join(tempDir.path, '$fileName.zip');
      await stream.pipe(File(artifactPath).openWrite());
      await artifactManager.extractZip(
        zipFile: File(artifactPath),
        outputDirectory: Directory(outputPath),
      );
      if (_nativeDesktopArm64) {
        DesktopArchitecture.validateBinary(
          File(p.join(outputPath, fileName)),
          Arch.arm64,
          portableExecutable: this.platform.isWindows,
        );
      }
    } finally {
      // Only the downloaded zip lives here; it's extracted to [outputPath].
      tempDir.deleteTemporarySync();
    }
  }

  @override
  Future<String> get storageUrl async {
    var artifactName = 'patch-';
    if (this.platform.isMacOS) {
      final useArm64 =
          abi.current == Abi.macosArm64 && await _supportsArm64Patch();
      artifactName += useArm64 ? 'darwin-arm64.zip' : 'darwin-x64.zip';
    } else if (this.platform.isLinux) {
      artifactName += DesktopArchitecture.native('linux') == Arch.arm64
          ? 'linux-arm64.zip'
          : 'linux-x64.zip';
    } else if (this.platform.isWindows) {
      artifactName += DesktopArchitecture.native('windows') == Arch.arm64
          ? 'windows-arm64.zip'
          : 'windows-x64.zip';
    }

    return '${this.cache.shorebirdToolsBaseUrl}/$artifactName';
  }

  Future<bool> _supportsArm64Patch() async {
    final revision = shorebirdEnv.flutterRevision;
    final version = await shorebirdFlutter.resolveFlutterVersion(revision);
    return arm64PatchSupportConstraint.isSatisfiedBy(
      version: version ?? arm64PatchSupportConstraint.minVersion,
      revision: revision,
    );
  }

  @override
  String? get checksum => null;
}

/// {@template bundle_tool_artifact}
/// The bundletool.jar artifact.
/// Used for interacting with Android app bundles (aab).
/// {@endtemplate}
class BundleToolArtifact extends CachedArtifact {
  /// {@macro bundle_tool_artifact}
  BundleToolArtifact({required super.cache, required super.platform});

  /// The pinned bundletool release.
  ///
  /// Bump this and [sha256] together with `scripts/update_bundletool.sh`,
  /// which the weekly `update_bundletool` workflow runs for us.
  static const version = '1.18.3';

  /// SHA-256 checksum of `bundletool-all-<version>.jar`.
  static const sha256 =
      'a099cfa1543f55593bc2ed16a70a7c67fe54b1747bb7301f37fdfd6d91028e29';

  @override
  String get fileName => 'bundletool.jar';

  /// Only Android commands run bundletool; see [Cache.ensure].
  @override
  bool get onDemand => true;

  @override
  bool get isExecutable => false;

  @override
  Future<String> get storageUrl async => shorebirdEnv.bundletoolUrl;

  @override
  String? get checksum => sha256;
}
