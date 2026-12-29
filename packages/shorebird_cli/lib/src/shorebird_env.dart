import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io' hide Platform;

import 'package:checked_yaml/checked_yaml.dart';
import 'package:cli_util/cli_util.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/cache.dart';
import 'package:shorebird_cli/src/config/shorebird_yaml.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_apple_boot_mount.dart';
import 'package:shorebird_cli/src/shorebird_cli_command_runner.dart';
import 'package:shorebird_cli/src/user_config.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:yaml/yaml.dart';

/// Exception thrown when the Shorebird cache appears to be corrupted.
class CacheCorruptedException implements Exception {
  /// Creates a [CacheCorruptedException] explaining why the cache is
  /// considered corrupted via [reason] (a complete sentence).
  ///
  /// [remedy] is the advice shown after [reason]. It defaults to wiping the
  /// whole cache, which is the right answer only when nothing narrower is
  /// known: that wipe takes every installed Flutter revision with it, so a
  /// caller that can name a smaller repair should pass it.
  const CacheCorruptedException(
    this.reason, {
    this.remedy =
        'Your Shorebird installation may be corrupted. '
        "Try running 'shorebird cache clean' and retrying.",
  });

  /// Human-readable explanation of why the cache is considered corrupted.
  final String reason;

  /// Human-readable advice on how to recover.
  final String remedy;

  @override
  String toString() => '$reason $remedy';
}

/// The Shorebird auth service the CLI uses unless `AUTH_SERVICE_URL` names
/// another.
const defaultAuthServiceUrl = 'http://localhost:8080/auth';

/// Where Flutter downloads its engine and SDK artifacts from unless
/// `SHOREBIRD_DOWNLOAD_URL` names another, such as a mirror.
const defaultDownloadUrl = 'http://localhost:8080/download.flutter.io';

/// The Shorebird Flutter fork the CLI clones unless
/// `SHOREBIRD_FLUTTER_GIT_URL` names another, such as a mirror.
const defaultFlutterGitUrl = 'https://github.com/tony-cloud/flutter.git';

/// The bundletool jar the CLI downloads unless `SHOREBIRD_BUNDLETOOL_URL`
/// names another, such as a mirror. Whichever URL serves it, the jar must
/// match the checksum the CLI expects.
const defaultBundletoolUrl =
    'https://github.com/google/bundletool/releases/download/${BundleToolArtifact.version}/bundletool-all-${BundleToolArtifact.version}.jar';

/// The Shorebird web console for the production code push server.
const defaultConsoleUrl = 'http://localhost:8080';

const _localP4Host = 'darwin-arm64';
const _localP4Scope = 'darwin-arm64-android-arm64-native-runtime';
const _appleP4Scope = 'darwin-arm64-macos-arm64-interpreter-full';
const _iosAotLinkScope = 'darwin-arm64-ios-arm64-aot-link';
const _appleScopes = {_appleP4Scope, _iosAotLinkScope};
const _appleBuildStatePath = 'flutter/bin/cache/shorebird/state';
final _catalogDigest = RegExp(r'^[a-f0-9]{64}$');

/// A Shorebird-hosted environment: a code push server, the auth service whose
/// tokens it accepts, and the web console that manages it.
///
/// The one place these are paired, so that whichever way the CLI is pointed
/// at a server (`--dev`, `SHOREBIRD_HOSTED_URL`, or `base_url` in
/// shorebird.yaml) its auth service and console follow from it, and cannot
/// drift from it.
typedef ShorebirdEnvironment = ({
  String hostedUrl,
  String authServiceUrl,
  String consoleUrl,
});

/// The production environment, which the CLI uses by default.
const productionEnvironment = (
  hostedUrl: 'http://localhost:8080',
  authServiceUrl: defaultAuthServiceUrl,
  consoleUrl: defaultConsoleUrl,
);

/// The environment variable naming the development code push server that the
/// hidden `--dev` flag selects.
const devHostedUrlVariable = 'SHOREBIRD_DEV_HOSTED_URL';

/// The development environment the hidden `--dev` flag selects, or null when
/// [devHostedUrlVariable] is unset.
///
/// The CLI names no Shorebird-hosted service itself (hardening plan section
/// 7.3): a development server, its auth service
/// (`SHOREBIRD_DEV_AUTH_SERVICE_URL`, default `<server>/auth`) and its console
/// (`SHOREBIRD_DEV_CONSOLE_URL`, default the server) are explicit opt-ins.
ShorebirdEnvironment? get devEnvironment {
  String? variable(String name) {
    final value = platform.environment[name]?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  final hostedUrl = variable(devHostedUrlVariable);
  if (hostedUrl == null) return null;
  return (
    hostedUrl: hostedUrl,
    authServiceUrl:
        variable('SHOREBIRD_DEV_AUTH_SERVICE_URL') ?? '$hostedUrl/auth',
    consoleUrl: variable('SHOREBIRD_DEV_CONSOLE_URL') ?? hostedUrl,
  );
}

/// The known environments, matched by the host of their code push server (see
/// [ShorebirdEnv.hostedEnvironment]): production, plus the explicitly
/// configured [devEnvironment].
List<ShorebirdEnvironment> get shorebirdEnvironments {
  return [productionEnvironment, ?devEnvironment];
}

/// How the vended Flutter resolves artifacts (see
/// [ShorebirdEnv.artifactOrigins]).
enum ArtifactOriginMode {
  /// Official-compatible artifacts direct, custom artifacts through the signed
  /// catalog from the custom artifact store. The default.
  split,

  /// One all-in-one artifact proxy serves every artifact (compatibility).
  legacyMirror,
}

/// Thrown when artifact origin settings contradict each other.
class ArtifactOriginConflict implements Exception {
  /// Creates an [ArtifactOriginConflict] explaining [message].
  const ArtifactOriginConflict(this.message);

  /// What conflicts, and what to set instead.
  final String message;

  @override
  String toString() => message;
}

/// A reference to whether the hidden `--dev` global flag was passed.
final isDevModeRef = create(() => false);

/// Whether the hidden `--dev` global flag was passed: the CLI talks to the
/// explicitly configured [devEnvironment] unless `SHOREBIRD_HOSTED_URL` or
/// `AUTH_SERVICE_URL` name another server.
bool get isDevMode => read(isDevModeRef, orElse: () => false);

/// A reference to a [ShorebirdEnv] instance.
final shorebirdEnvRef = create(ShorebirdEnv.new);

/// The [ShorebirdEnv] instance available in the current zone.
ShorebirdEnv get shorebirdEnv => read(shorebirdEnvRef);

/// {@template shorebird_env}
/// A class that provides access to shorebird environment metadata.
/// {@endtemplate}
class ShorebirdEnv {
  /// {@macro shorebird_env}
  const ShorebirdEnv({
    String? flutterRevisionOverride,
    String? flutterProjectRootOverride,
  }) : _flutterRevisionOverride = flutterRevisionOverride,
       _flutterProjectRootOverride = flutterProjectRootOverride;

  /// Copy the [ShorebirdEnv] and optionally override the flutter revision.
  ShorebirdEnv copyWith({String? flutterRevisionOverride}) => ShorebirdEnv(
    flutterRevisionOverride:
        flutterRevisionOverride ?? _flutterRevisionOverride,
    flutterProjectRootOverride: _flutterProjectRootOverride,
  );

  /// Default URL for the open self-hosted Shorebird server.
  static const defaultHostedUrl = 'http://localhost:8080';

  /// Default auth service URL for the open self-hosted Shorebird server.
  static const defaultAuthServiceUrl = '$defaultHostedUrl/auth';

  /// Default JWT issuer used by the open self-hosted server.
  static const defaultJwtIssuer = 'shorebird-auth';

  final String? _flutterRevisionOverride;
  final String? _flutterProjectRootOverride;

  /// The application config directory for the Shorebird CLI, found from the
  /// scoped [platform]'s environment (`HOME`, `XDG_CONFIG_HOME` or `APPDATA`)
  /// so that tests can point it at a temporary directory.
  Directory get configDirectory {
    return Directory(
      BaseDirectories(
        executableName,
        environment: platform.environment,
      ).configHome,
    );
  }

  /// The directory where shorebird logs are stored.
  Directory get logsDirectory {
    return Directory(p.join(configDirectory.path, 'logs'));
  }

  /// The root directory of the Shorebird install.
  ///
  /// Historically the CLI was launched from a snapshot under $ROOT/bin/cache.
  /// Compiled open-source CLI bundles place the executable under $ROOT/bin, so
  /// first look for the install metadata and fall back to the legacy layout.
  Directory get shorebirdRoot {
    final script = platform.script;
    final appleRoot = _appleRootsByScript[script];
    if (appleRoot != null) return appleRoot;
    final scriptDirectory = File(script.toFilePath()).parent;
    var candidate = scriptDirectory;

    while (true) {
      final flutterVersionFile = File(
        p.join(candidate.path, 'bin', 'internal', 'flutter.version'),
      );
      if (flutterVersionFile.existsSync()) return candidate;

      final parent = candidate.parent;
      if (parent.path == candidate.path) break;
      candidate = parent;
    }

    return scriptDirectory.parent.parent;
  }

  /// The Shorebird engine revision.
  String get shorebirdEngineRevision {
    final files = [
      File(p.join(flutterDirectory.path, 'bin', 'internal', 'engine.version')),
      File(p.join(shorebirdRoot.path, 'bin', 'internal', 'engine.version')),
    ];
    for (final file in files) {
      if (!file.existsSync()) continue;
      try {
        return file.readAsStringSync().trim();
      } on FileSystemException {
        break;
      }
    }

    throw CacheCorruptedException(
      'Could not read ${files.map((file) => file.path).join(' or ')}.',
    );
  }

  /// Get the Shorebird Flutter revision.
  String get flutterRevision {
    final override = _flutterRevisionOverride;
    if (override == null) return _installedFlutterRevision;
    if (ToolchainSecurity.load(shorebirdRoot).profile.isHardened) {
      _assertPinnedFlutterRevision(override);
    }
    return override;
  }

  void _assertPinnedFlutterRevision(String revision) {
    final installed = _installedFlutterRevision;
    if (revision != installed || !_revisionPattern.hasMatch(installed)) {
      throw ToolchainSecurityException(
        'Flutter revision $revision disagrees with the installed pin '
        '$installed. Select an authenticated installation for that revision.',
      );
    }
  }

  String get _installedFlutterRevision {
    final file = File(
      p.join(shorebirdRoot.path, 'bin', 'internal', 'flutter.version'),
    );
    try {
      return file.readAsStringSync().trim();
    } on FileSystemException {
      throw CacheCorruptedException('Could not read ${file.path}.');
    }
  }

  /// The source distribution's release, bound to both pins shipped with it.
  /// A project override or a cached checkout may name a different SDK.
  ({String version, String revision})? get pinnedFlutterRelease {
    final root = shorebirdRoot;
    if (ToolchainSecurity.load(root).profile.isHardened) return null;
    String readInternal(String name) =>
        File(p.join(root.path, 'bin', 'internal', name)).readAsStringSync();

    try {
      final release = decodeJsonWithoutDuplicateKeys(
        readInternal('flutter.release.json'),
      );
      if (release is! Map<String, Object?> || release.length != 3) return null;
      final version = release['flutter_version'];
      final revision = release['flutter_revision'];
      final engine = release['engine_revision'];
      if (version is! String || revision is! String || engine is! String) {
        return null;
      }
      final parsed = Version.parse(version);
      if (version != '${parsed.major}.${parsed.minor}.${parsed.patch}' ||
          !_revisionPattern.hasMatch(revision) ||
          !_revisionPattern.hasMatch(engine) ||
          revision != readInternal('flutter.version').trim() ||
          engine != readInternal('engine.version').trim()) {
        return null;
      }
      return (version: version, revision: revision);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static final _revisionPattern = RegExp(r'^[a-f0-9]{40}$');

  /// The catalog digest supplied by the installed hardened distribution.
  String? get artifactCatalogSha256 => _artifactPins()?.digest;

  /// Whether the installed catalog is bound to the Android ARM64 producer.
  bool get hasProtectedAndroidRuntime =>
      _artifactPins()?.scope == _localP4Scope;

  /// Whether the installed catalog is bound to the macOS ARM64 producer.
  bool get hasProtectedMacosInterpreter =>
      _artifactPins()?.scope == _appleP4Scope;

  /// Whether the installed catalog is bound to the iOS ARM64 linker.
  bool get hasProtectedIosAotLink => _artifactPins()?.scope == _iosAotLinkScope;

  /// The enrolled account's writable state within a protected Apple install.
  Directory? get appleBuildState {
    final root = shorebirdRoot;
    if (!_claimsProtectedAppleInstall(root)) return null;
    _assertProtectedAppleInstall();
    return Directory(p.join(root.path, _appleBuildStatePath));
  }

  bool _claimsProtectedAppleInstall(Directory root) {
    final script = platform.script;
    if (_appleRootsByScript.containsKey(script)) return true;
    bool claims(String relative, String marker, int limit) {
      final file = File(p.join(root.path, relative));
      return file.existsSync() &&
          file.lengthSync() <= limit &&
          file.readAsStringSync().contains(marker);
    }

    final hasClaim =
        shorebirdSignedAppleClaimed(root.path) ||
        _appleScopes.any(
          (scope) =>
              claims(
                'bin/internal/shorebird_dart_sdk.pins',
                'local_scope $scope',
                16 * 1024,
              ) ||
              claims('.shorebird-install/local-scope.json', scope, 16 * 1024),
        ) ||
        claims(
          '.shorebird-install/cache-authority.json',
          'shorebird-apple-immutable-v1',
          1024,
        );
    if (hasClaim) _appleRootsByScript[script] = root;
    return hasClaim;
  }

  void _assertProtectedAppleInstall() {
    if (!_appleScopes.contains(_artifactPins()?.scope)) {
      throw const ToolchainSecurityException(
        'The protected Apple authority requires its installed scope.',
      );
    }
  }

  ({String digest, String? scope})? _artifactPins() {
    final root = shorebirdRoot;
    final appleRequired = _claimsProtectedAppleInstall(root);
    final security = ToolchainSecurity.load(root);
    if (!security.profile.isHardened && !appleRequired) return null;
    final lock = File(
      p.join(root.path, 'bin', 'internal', 'shorebird_dart_sdk.pins'),
    );
    Never invalid() => throw ToolchainSecurityException(
      '${lock.path} is missing or disagrees with the installed toolchain.',
    );
    final List<String> lines;
    try {
      lines = lock.readAsLinesSync();
    } on FileSystemException {
      invalid();
    }
    final fields = <String, String>{};
    final assets = <List<String>>[];
    for (final line in lines) {
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.first == 'asset') {
        assets.add(parts);
        continue;
      }
      if (parts.length != 2 || fields.containsKey(parts.first)) invalid();
      fields[parts.first] = parts.last;
    }
    final digest = fields['catalog_sha256'];
    final local = fields['contract_version'] == '3';
    if (!security.profile.isHardened ||
        (appleRequired &&
            (!local || !_appleScopes.contains(fields['local_scope']))) ||
        fields['schema'] != 'open-shorebird.dart-sdk-lock' ||
        (!local && fields['contract_version'] != '2') ||
        fields['security_profile'] != security.profile.value ||
        fields['toolchain_id'] != security.toolchainId ||
        fields['diversification_profile_id'] !=
            (security.diversificationProfileId ?? 'none') ||
        digest == null ||
        !_catalogDigest.hasMatch(digest) ||
        (!local &&
            (fields.containsKey('local_scope') ||
                fields.containsKey('local_scope_sha256')))) {
      invalid();
    }
    if (local) _checkLocalP4Pins(lock, fields, assets, security, invalid);
    return (digest: digest, scope: fields['local_scope']);
  }

  void _checkLocalP4Pins(
    File lock,
    Map<String, String> fields,
    List<List<String>> assets,
    ToolchainSecurity security,
    Never Function() invalid,
  ) {
    final scopeSha = fields['local_scope_sha256'];
    final scopeKind = fields['local_scope'];
    final apple = _appleScopes.contains(scopeKind);
    final id = security.toolchainId!;
    final root = shorebirdRoot;
    const lockKeys = <String>{
      'schema',
      'contract_version',
      'engine_revision',
      'dart_sdk_revision',
      'upstream_engine_revision',
      'catalog_sha256',
      'toolchain_id',
      'security_profile',
      'diversification_profile_id',
      'local_scope',
      'local_scope_sha256',
    };
    if (Abi.current() != Abi.macosArm64 ||
        security.profile.value != 'hardened' ||
        security.developmentExceptions ||
        fields.length != lockKeys.length ||
        !fields.keys.every(lockKeys.contains) ||
        !const {_localP4Scope, ..._appleScopes}.contains(scopeKind) ||
        scopeSha == null ||
        !_catalogDigest.hasMatch(scopeSha) ||
        <String>[
          'engine_revision',
          'dart_sdk_revision',
          'upstream_engine_revision',
        ].any(
          (field) => !RegExp(r'^[0-9a-f]{40}$').hasMatch(fields[field] ?? ''),
        ) ||
        assets.length != 1 ||
        assets.single.length != 6 ||
        assets.single[1] != 'dart-sdk-$_localP4Host.zip' ||
        !_catalogDigest.hasMatch(assets.single[2]) ||
        !_catalogDigest.hasMatch(assets.single[4]) ||
        <String>[assets.single[3], assets.single[5]].any(
          (value) =>
              !RegExp(r'^[1-9][0-9]*$').hasMatch(value) ||
              int.tryParse(value) == null,
        ) ||
        p.basename(root.path) != _localP4Host ||
        p.basename(root.parent.path) != id.substring(7)) {
      invalid();
    }
    final protectedPaths = <String>{root.path};
    String protectedFile(String name, int max) {
      final file = File(p.join(root.path, name));
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          file.statSync().mode & 0x12 != 0 ||
          file.lengthSync() > max) {
        invalid();
      }
      protectedPaths.add(file.path);
      return file.readAsStringSync();
    }

    try {
      const directory = '.shorebird-install';
      final metadata = Directory(p.join(root.path, directory));
      protectedPaths.add(metadata.path);
      if (<Directory>[root, metadata].any(
            (dir) =>
                FileSystemEntity.typeSync(dir.path, followLinks: false) !=
                    FileSystemEntityType.directory ||
                dir.statSync().mode & 0x12 != 0,
          ) ||
          protectedFile('bin/internal/shorebird_install.tsv', 256) !=
              '$id\t$_localP4Host\n') {
        invalid();
      }
      final inventory = protectedFile(
        '$directory/members.tsv',
        16 * 1024 * 1024,
      ).split('\n');
      String pinned(String name, int limit, String? expected) {
        final content = protectedFile(name, limit);
        final bytes = utf8.encode(content);
        final digest = sha256.convert(bytes).toString();
        if ((expected != null && digest != expected) ||
            !inventory.contains('F\t${bytes.length}\t$digest\t$name')) {
          invalid();
        }
        return content;
      }

      pinned(p.relative(lock.path, from: root.path), 16 * 1024, null);
      if (apple) {
        pinned('bin/internal/toolchain_security.json', 16 * 1024, null);
        pinned('bin/internal/shorebird_install.tsv', 256, null);
        pinned('bin/internal/artifact-catalog.v4.json.sig', 16 * 1024, null);
      }
      final scopeText = pinned(
        '$directory/local-scope.json',
        16 * 1024,
        scopeSha,
      );
      final scope = jsonDecode(scopeText);
      final expected = <String, Object?>{
        'schema': 'open-shorebird.p4-local-producer-scope',
        'contract_version': apple ? 2 : 1,
        'scope': scopeKind,
        'host': _localP4Host,
        'target': switch (scopeKind) {
          _iosAotLinkScope => 'ios-arm64',
          _appleP4Scope => 'macos-arm64',
          _ => 'android-arm64',
        },
        'execution': 'native',
        'provenance': 'locally-controlled-build',
        'security_profile': 'hardened',
        'diversification_profile_id': null,
        'toolchain_id': id,
        'catalog_sha256': fields['catalog_sha256'],
      };
      const digestFields = <String>{
        'selection_sha256',
        'producer_record_sha256',
        'signer_policy_sha256',
        'release_trust_sha256',
      };
      if (scope is! Map<String, Object?> ||
          scope.length != expected.length + digestFields.length ||
          scope['contract_version'] is! int ||
          expected.entries.any(
            (entry) =>
                !scope.containsKey(entry.key) ||
                scope[entry.key] != entry.value,
          ) ||
          digestFields.any(
            (key) =>
                scope[key] is! String ||
                !_catalogDigest.hasMatch(scope[key]! as String),
          ) ||
          jsonEncode(<String, Object?>{
                for (final key in scope.keys.toList()..sort()) key: scope[key],
              }) !=
              scopeText) {
        invalid();
      }
      final selection = jsonDecode(
        pinned(
          '$directory/selection.json',
          64 * 1024,
          scope['selection_sha256']! as String,
        ),
      );
      if (selection is! Map<String, Object?> ||
          selection['toolchain_id'] != id ||
          (apple &&
              (selection['security_profile'] != 'hardened' ||
                  !selection.containsKey('diversification_profile_id') ||
                  selection['diversification_profile_id'] != null)) ||
          selection['catalog_sha256'] != fields['catalog_sha256'] ||
          selection['release_root'] != security.releaseRoot ||
          selection['min_delegations_version'] is! int ||
          selection['min_delegations_version'] !=
              security.minDelegationsVersion ||
          <String>[
            'engine_revision',
            'upstream_engine_revision',
            'dart_sdk_revision',
          ].any((key) => selection[key] != fields[key])) {
        invalid();
      }
      pinned(
        '$directory/p4-local-producer-record.json',
        256 * 1024,
        scope['producer_record_sha256']! as String,
      );
      pinned(
        'bin/internal/shorebird_artifact_trust.json',
        64 * 1024,
        scope['signer_policy_sha256']! as String,
      );
      pinned(
        'bin/internal/shorebird_release_trust.json',
        32 * 1024,
        scope['release_trust_sha256']! as String,
      );
      pinned(
        'bin/internal/artifact-catalog.v4.json',
        8 * 1024 * 1024,
        fields['catalog_sha256'],
      );
      if (apple) {
        pinned(
          'flutter/bin/internal/members/${assets.single[4]}.tsv',
          8 * 1024 * 1024,
          assets.single[4],
        );
        final authority = pinned('$directory/cache-authority.json', 1024, null);
        const verifier = 'bin/internal/shorebird_sdk_members.pl';
        pinned(verifier, 64 * 1024, null);
        protectedPaths.addAll([
          for (final name in [
            'flutter/bin/flutter',
            'flutter/bin/dart',
            'flutter/bin/internal/shared.sh',
            'flutter/bin/internal/shorebird_bootstrap.sh',
            'flutter/bin/internal/shorebird_sdk_members.pl',
            'flutter/bin/cache/dart-sdk/bin/dart',
          ])
            p.join(root.path, name),
        ]);
        if (shorebirdSignedAppleClaimed(root.path)) {
          final image = switch (scopeKind) {
            _iosAotLinkScope => ShorebirdSignedApple.ios,
            _appleP4Scope => ShorebirdSignedApple.macos,
            _ => invalid(),
          };
          final layout = pinned(
            'flutter/bin/cache/shorebird/layout',
            1024,
            null,
          );
          pinned(image.record, 256 * 1024, null);
          if (layout != '${image.layout}\n' ||
              !RegExp(
                r'^\{"build_uid":[1-9][0-9]*,'
                '"layout":"${image.layout}",'
                r'"schema_version":1\}$',
              ).hasMatch(authority) ||
              !shorebirdSignedAppleValid(root.path, [
                ...protectedPaths,
                p.join(root.path, _appleBuildStatePath),
              ], image)) {
            throw const ToolchainSecurityException(
              'The signed Apple installation failed verification. '
              'Select the authenticated read-only image.',
            );
          }
          return;
        }
        if (!shorebirdAppleMountsValid(root.path, [
          ...protectedPaths,
          p.join(root.path, _appleBuildStatePath),
        ])) {
          _verifiedAppleInstalls.remove(root.path);
          throw const ToolchainSecurityException(
            'Select a protected Apple installation on the boot Data volume.',
          );
        }
        final slotIdentity = _checkAppleInstallOwnership(
          root,
          protectedPaths,
          authority,
          invalid,
        );
        final verificationKey = (slotIdentity, scopeSha, authority);
        if (_verifiedAppleInstalls[root.path] != verificationKey) {
          _verifiedAppleInstalls.remove(root.path);
          final checked = Process.runSync('/usr/bin/env', [
            '-i',
            'LC_ALL=C',
            '/usr/bin/perl',
            p.join(root.path, verifier),
            root.path,
            '--apple',
          ], includeParentEnvironment: false);
          if (checked.exitCode != 0) invalid();
          _verifiedAppleInstalls[root.path] = verificationKey;
        }
      }
    } on FileSystemException {
      invalid();
    } on FormatException {
      invalid();
    }
  }

  static final _appleRootsByScript = <Uri, Directory>{};
  static final _verifiedAppleInstalls = <String, (String, String, String)>{};

  static String _checkAppleInstallOwnership(
    Directory root,
    Set<String> protectedPaths,
    String authority,
    Never Function() invalid,
  ) {
    final parents = <String>{};
    for (final path in protectedPaths) {
      var directory = File(path).parent;
      while (parents.add(directory.path)) {
        if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
                FileSystemEntityType.directory ||
            (directory.statSync().mode & 0x12 != 0 &&
                (p.isWithin(root.path, directory.path) ||
                    directory.statSync().mode & 0x200 == 0))) {
          invalid();
        }
        directory = directory.parent;
      }
    }
    final paths = {...protectedPaths, ...parents}.toList();
    final statePath = p.join(root.path, _appleBuildStatePath);
    final stat = Process.runSync('/usr/bin/stat', [
      '-f',
      '%d %i %u %p',
      ...paths,
      statePath,
    ]);
    final current = Process.runSync('/usr/bin/id', ['-u']);
    final identities = (stat.stdout as String).trim().split('\n');
    final rootOwned = RegExp(r'^[0-9]+ [0-9]+ 0 [0-7]+$');
    final stateIdentity = RegExp(
      r'^[0-9]+ [0-9]+ ([1-9][0-9]*) 40700$',
    ).firstMatch(identities.last);
    final enrolled = RegExp(
      r'^\{"build_uid":([1-9][0-9]*),"layout":"shorebird-apple-immutable-v1",'
      r'"schema_version":1\}$',
    ).firstMatch(authority);
    if (stat.exitCode != 0 ||
        current.exitCode != 0 ||
        identities.length != paths.length + 1 ||
        !identities.take(paths.length).every(rootOwned.hasMatch) ||
        stateIdentity == null ||
        enrolled == null ||
        stateIdentity[1] != enrolled[1] ||
        enrolled[1] != (current.stdout as String).trim()) {
      invalid();
    }
    final acl = Process.runSync('/bin/ls', ['-lde', ...paths]);
    if (acl.exitCode != 0 ||
        RegExp(
          r'^\s+\d+: .*\ballow\b.*\b'
          r'(?:write\w*|append|delete\w*|add_file|add_subdirectory|chown)\b',
          multiLine: true,
        ).hasMatch(acl.stdout as String)) {
      invalid();
    }
    final stateAcl = Process.runSync('/bin/ls', ['-lde', statePath]);
    if (stateAcl.exitCode != 0 ||
        RegExp(
          r'^\s+\d+: ',
          multiLine: true,
        ).hasMatch(stateAcl.stdout as String)) {
      invalid();
    }
    return identities.join('\n');
  }

  /// Whether the project uses package:shorebird_code_push.
  bool get usesShorebirdCodePushPackage {
    final pubspec = getPubspecYaml();
    return pubspec?.dependencies.containsKey('shorebird_code_push') ?? false;
  }

  /// The root of the Shorebird-vended Flutter git checkout.
  Directory get flutterDirectory =>
      flutterDirectoryForRevision(flutterRevision);

  /// Parent containing revision directories for all installed Flutter SDKs.
  Directory get flutterCacheDirectory =>
      Directory(p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter'));

  /// Resolves the checkout for [revision] within the installed toolchain.
  Directory flutterDirectoryForRevision(String revision) {
    final root = shorebirdRoot;
    if (_claimsProtectedAppleInstall(root)) {
      _assertProtectedAppleInstall();
    } else if (!ToolchainSecurity.load(root).profile.isHardened) {
      return Directory(p.join(flutterCacheDirectory.path, revision));
    }
    _assertPinnedFlutterRevision(revision);
    return Directory(p.join(root.path, 'flutter'));
  }

  /// Flutter's framework version from the protected installation metadata.
  String get installedFlutterVersion {
    final metadata = File(
      p.join(flutterDirectory.path, 'bin', 'cache', 'flutter.version.json'),
    );
    final version = jsonDecode(metadata.readAsStringSync());
    if (version is Map<String, dynamic> &&
        version['frameworkRevision'] == flutterRevision &&
        version['frameworkVersion'] is String) {
      return version['frameworkVersion'] as String;
    }
    throw CacheCorruptedException(
      'Invalid Flutter version metadata at ${metadata.path}.',
      remedy: 'Repair the selected toolchain with the authenticated installer.',
    );
  }

  /// A bare, treeless clone of the Flutter fork that answers version and ref
  /// lookups when no Flutter checkout is installed. It sits beside the
  /// Flutter cache rather than in it, so pruning never takes it for a
  /// revision.
  Directory get flutterRefsDirectory {
    return Directory(
      p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter-refs'),
    );
  }

  /// The pin cache the `flutter` and `dart` shims in bin/ read: one file per
  /// `flutter_version` pin, named for it and holding the revision it
  /// resolved to and the CLI's Flutter revision it resolved under. See
  /// bin/internal/flutter_shim.sh.
  Directory get flutterPinsDirectory {
    return Directory(
      p.join(shorebirdRoot.path, 'bin', 'cache', 'flutter_pins'),
    );
  }

  /// The Shorebird-vended Flutter binary.
  File get flutterBinaryFile {
    final flutter = platform.isWindows ? 'flutter.bat' : 'flutter';
    return File(p.join(flutterDirectory.path, 'bin', flutter));
  }

  /// The Shorebird-vended Dart binary.
  File get dartBinaryFile {
    final dart = platform.isWindows ? 'dart.bat' : 'dart';
    return File(p.join(flutterDirectory.path, 'bin', dart));
  }

  /// The Cocoapods lockfile for this project's iOS app.
  File get iosPodfileLockFile {
    return File(p.join(getFlutterProjectRoot()!.path, 'ios', 'Podfile.lock'));
  }

  /// The hash of the Podfile.lock file for this project's iOS app. Will be null
  /// if the file does not exist.
  String? get iosPodfileLockHash {
    if (!iosPodfileLockFile.existsSync()) return null;
    return sha256.convert(iosPodfileLockFile.readAsBytesSync()).toString();
  }

  /// The Cocoapods lockfile for this project's macOS app.
  File get macosPodfileLockFile {
    return File(p.join(getFlutterProjectRoot()!.path, 'macos', 'Podfile.lock'));
  }

  /// The hash of the Podfile.lock file for this project's macOS app. Will be
  /// null if the file does not exist.
  String? get macosPodfileLockHash {
    if (!macosPodfileLockFile.existsSync()) return null;
    return sha256.convert(macosPodfileLockFile.readAsBytesSync()).toString();
  }

  /// The build directory of the current shorebird project.
  Directory get buildDirectory {
    return Directory(p.join(getFlutterProjectRoot()!.path, 'build'));
  }

  /// Where the link supplement files are stored.
  // TODO(eseidel): Make this not iOS specific.
  Directory get iosSupplementDirectory =>
      Directory(p.join(buildDirectory.path, 'ios', 'shorebird'));

  /// Where `flutter build macos` writes the arm64 snapshot's link supplement
  /// files, on Flutter versions that link macOS arm64 patches.
  Directory get macosSupplementDirectory =>
      Directory(p.join(buildDirectory.path, 'macos', 'shorebird'));

  /// The `shorebird.yaml` file for this project.
  File getShorebirdYamlFile({required Directory cwd}) {
    return File(p.join(cwd.path, 'shorebird.yaml'));
  }

  /// The `pubspec.yaml` file for this project.
  File getPubspecYamlFile({required Directory cwd}) {
    return File(p.join(cwd.path, 'pubspec.yaml'));
  }

  /// The `pubspec.lock` file for this project.
  File getPubspecLockFile({required Directory cwd}) {
    return File(p.join(cwd.path, 'pubspec.lock'));
  }

  /// Finds nearest ancestor file
  /// relative to the [cwd] that satisfies [where].
  File? findNearestAncestor({
    required File? Function(String path) where,
    Directory? cwd,
  }) {
    Directory? prev;
    var dir = cwd ?? Directory.current;
    while (prev?.path != dir.path) {
      final file = where(dir.path);
      if (file?.existsSync() ?? false) return file;
      prev = dir;
      dir = dir.parent;
    }
    return null;
  }

  /// Returns the root directory of the nearest Shorebird project.
  Directory? getShorebirdProjectRoot() {
    final file = findNearestAncestor(
      where: (path) => getShorebirdYamlFile(cwd: Directory(path)),
    );
    if (file == null || !file.existsSync()) return null;
    return Directory(p.dirname(file.path));
  }

  /// Returns the root directory of the nearest Flutter project.
  Directory? getFlutterProjectRoot() {
    if (_flutterProjectRootOverride != null) {
      return Directory(_flutterProjectRootOverride);
    }
    final file = findNearestAncestor(
      where: (path) => getPubspecYamlFile(cwd: Directory(path)),
    );
    if (file == null || !file.existsSync()) return null;
    return Directory(p.dirname(file.path));
  }

  /// The `shorebird.yaml` file for this project, parsed into a [ShorebirdYaml]
  /// object.
  ///
  /// Returns `null` if the file does not exist.
  /// Throws a [ParsedYamlException] if the file exists but is invalid.
  ShorebirdYaml? getShorebirdYaml() {
    final root = getShorebirdProjectRoot();
    if (root == null) return null;
    final file = getShorebirdYamlFile(cwd: root);
    final yaml = file.readAsStringSync();
    final reserved = reservedSecurityKeysIn(yaml);
    if (reserved.isNotEmpty) {
      final document = loadYamlNode(yaml, sourceUrl: file.uri);
      final keyNode = document is YamlMap
          ? document.nodes.keys.whereType<YamlNode>().firstWhere(
              (key) => key.value == reserved.first,
              orElse: () => document,
            )
          : document;
      throw ParsedYamlException(
        'shorebird.yaml must not set ${reserved.join(', ')}. Only '
        '`shorebird release` decides the security profile; remove '
        '${reserved.length == 1 ? 'this key' : 'these keys'} from '
        'shorebird.yaml.',
        keyNode,
      );
    }
    return checkedYamlDecode(yaml, (m) => ShorebirdYaml.fromJson(m!));
  }

  /// The `pubspec.yaml` file for this project, parsed into a [Pubspec] object.
  ///
  /// Returns `null` if the file does not exist.
  /// Throws a [ParsedYamlException] if the file exists but is invalid.
  Pubspec? getPubspecYaml() {
    final root = getFlutterProjectRoot();
    if (root == null) return null;
    try {
      final yaml = getPubspecYamlFile(cwd: root).readAsStringSync();
      return Pubspec.parse(yaml, lenient: true);
    } on Exception {
      return null;
    }
  }

  /// Whether the current project has a `shorebird.yaml` file.
  bool get hasShorebirdYaml => getShorebirdYaml() != null;

  /// Whether the current project has a `pubspec.yaml` file.
  bool get hasPubspecYaml => getPubspecYaml() != null;

  /// Whether the current project's `pubspec.yaml` file contains a reference to
  /// `shorebird.yaml` in its `assets` section.
  bool get pubspecContainsShorebirdYaml {
    final pubspec = getPubspecYaml();
    if (pubspec == null) return false;
    if (pubspec.flutter == null) return false;
    if (pubspec.flutter!['assets'] == null) return false;
    final assets = pubspec.flutter!['assets'] as List;
    return assets.contains('shorebird.yaml');
  }

  /// Returns the Android package name from the pubspec.yaml file of a Flutter
  /// module.
  String? get androidPackageName {
    final pubspec = getPubspecYaml();
    final module = pubspec?.flutter?['module'] as Map?;
    return module?['androidPackage'] as String?;
  }

  /// The base URL for the Shorebird auth service: the
  /// `AUTH_SERVICE_URL` environment variable when it is set, otherwise the
  /// auth service of the [hostedEnvironment] the CLI talks to (so `--dev`,
  /// or `SHOREBIRD_HOSTED_URL` naming the dev server, selects
  /// the [devEnvironment]'s), otherwise [defaultAuthServiceUrl].
  Uri get authServiceUri => Uri.parse(
    _environmentOverride('AUTH_SERVICE_URL') ??
        hostedEnvironment?.authServiceUrl ??
        defaultAuthServiceUrl,
  );

  /// Whether login uses the open server's legacy `continue` callback.
  ///
  /// Servers mounted at `/auth` use that flow by default. Set
  /// `SHOREBIRD_AUTH_FLOW=oauth` for a standard OAuth server, or `legacy`
  /// for an open server mounted elsewhere.
  bool get useLegacyAuthFlow => switch (_environmentOverride(
    'SHOREBIRD_AUTH_FLOW',
  )?.toLowerCase()) {
    'legacy' => true,
    'oauth' => false,
    _ => authServiceUri.path.replaceFirst(RegExp(r'/+$'), '').endsWith('/auth'),
  };

  /// The Shorebird-hosted environment whose code push server [hostedUri]
  /// names, matched by host: [productionEnvironment] when [hostedUri] is
  /// null, and null for a server Shorebird does not host, such as a local
  /// one.
  ShorebirdEnvironment? get hostedEnvironment {
    final hosted = hostedUri;
    if (hosted == null) return productionEnvironment;
    return shorebirdEnvironments
        .where((env) => Uri.parse(env.hostedUrl).origin == hosted.origin)
        .firstOrNull;
  }

  /// Why the code push server may refuse the auth service's tokens, with
  /// what to set, or null when the two belong together (or the CLI cannot
  /// tell): `AUTH_SERVICE_URL` names a different auth service from the one
  /// a Shorebird-hosted server accepts, or the server is not one Shorebird
  /// hosts and `AUTH_SERVICE_URL` is unset, so the CLI fell back to
  /// [defaultAuthServiceUrl].
  String? get authServiceMismatch {
    final authOverride = _environmentOverride('AUTH_SERVICE_URL');
    final environment = hostedEnvironment;
    final serverHost =
        hostedUri?.host ?? Uri.parse(productionEnvironment.hostedUrl).host;
    if (environment == null) {
      if (authOverride != null) return null;
      return '$serverHost is not a Shorebird-hosted server, so the CLI '
          'signed in with $defaultAuthServiceUrl. If $serverHost uses '
          'another auth service, set AUTH_SERVICE_URL to it, then run '
          'shorebird login.';
    }
    if (authOverride == null) return null;
    final expected = Uri.parse(environment.authServiceUrl);
    if (Uri.parse(authOverride).host == expected.host) return null;
    return '$serverHost accepts tokens from ${environment.authServiceUrl}, '
        'but AUTH_SERVICE_URL is $authOverride. Unset AUTH_SERVICE_URL (or '
        'set it to ${environment.authServiceUrl}), then run shorebird login.';
  }

  /// The Maven repository the add-to-app (AAR) instructions name for
  /// `io.flutter` coordinates: `SHOREBIRD_MAVEN_BASE_URL`, else the legacy
  /// all-in-one mirror `SHOREBIRD_DOWNLOAD_URL`, else [defaultDownloadUrl]
  /// (the open artifact proxy).
  ///
  /// Hardened Gradle integrations get their local Maven repository from the
  /// Flutter artifact resolver.
  String get downloadUrl {
    final override =
        _environmentOverride('SHOREBIRD_MAVEN_BASE_URL') ??
        _environmentOverride('SHOREBIRD_DOWNLOAD_URL');
    if (override == null) return defaultDownloadUrl;
    return _trimTrailingSlashes(override);
  }

  /// How the vended Flutter resolves artifacts; the same precedence model as
  /// Flutter's `bin/internal/shorebird_dart_sdk.sh` and
  /// `flutter_tools/lib/src/shorebird/shorebird_artifact_origins.dart`
  /// (shorebird-workspace `docs/HARDENING_CONTRACTS.md` section 8).
  ///
  /// [ArtifactOriginMode.split] (the default): `FLUTTER_STORAGE_BASE_URL`
  /// names official-compatible artifacts only, custom artifacts come from
  /// `SHOREBIRD_ARTIFACT_BASE_URL` through the signed artifact catalog, and
  /// `PUB_HOSTED_URL` applies to Pub only.
  /// [ArtifactOriginMode.legacyMirror]: `SHOREBIRD_ORIGIN_MODE=legacy-mirror`,
  /// or the compatibility aliases `SHOREBIRD_DOWNLOAD_URL` /
  /// `SHOREBIRD_FLUTTER_STORAGE_BASE_URL` (or `FLUTTER_STORAGE_BASE_URL`
  /// naming the open artifact proxy), route every artifact through one
  /// all-in-one artifact proxy, as before.
  ///
  /// Throws [ArtifactOriginConflict] when settings contradict each other.
  ({ArtifactOriginMode mode, String? mirrorUrl}) get artifactOrigins {
    String? legacy;
    String? legacyName;
    for (final name in const [
      'SHOREBIRD_DOWNLOAD_URL',
      'SHOREBIRD_FLUTTER_STORAGE_BASE_URL',
    ]) {
      final value = _urlOverride(name);
      if (value == null) continue;
      if (legacy != null && legacy != value) {
        throw ArtifactOriginConflict(
          'Conflicting artifact mirror overrides: $legacyName=$legacy but '
          '$name=$value. Both name a legacy all-in-one artifact mirror. Set '
          'one of them, or neither.',
        );
      }
      legacy = value;
      legacyName = name;
    }
    final official = _urlOverride('FLUTTER_STORAGE_BASE_URL');
    if (legacy == null && official == defaultDownloadUrl) {
      legacy = official;
      legacyName = 'FLUTTER_STORAGE_BASE_URL';
    }
    final ArtifactOriginMode mode;
    switch (_environmentOverride('SHOREBIRD_ORIGIN_MODE')) {
      case null:
        mode = legacy == null
            ? ArtifactOriginMode.split
            : ArtifactOriginMode.legacyMirror;
      case 'split':
        if (legacy != null) {
          throw ArtifactOriginConflict(
            'SHOREBIRD_ORIGIN_MODE=split conflicts with $legacyName=$legacy, '
            'a legacy all-in-one mirror. Unset the mirror variable, or set '
            'SHOREBIRD_ORIGIN_MODE=legacy-mirror.',
          );
        }
        mode = ArtifactOriginMode.split;
      case 'legacy-mirror':
        mode = ArtifactOriginMode.legacyMirror;
        legacy ??= official ?? defaultDownloadUrl;
      case final other:
        throw ArtifactOriginConflict(
          'Unknown SHOREBIRD_ORIGIN_MODE=$other. Use split (default) or '
          'legacy-mirror.',
        );
    }
    if (mode == ArtifactOriginMode.legacyMirror &&
        official != null &&
        official != legacy) {
      throw ArtifactOriginConflict(
        'Conflicting artifact origins: FLUTTER_STORAGE_BASE_URL=$official but '
        'the legacy all-in-one mirror is $legacy. In legacy-mirror mode one '
        'mirror serves every artifact. Unset FLUTTER_STORAGE_BASE_URL or set '
        'it to the mirror.',
      );
    }
    return (mode: mode, mirrorUrl: legacy);
  }

  /// The environment the vended Flutter runs with, so its Dart SDK bootstrap
  /// and its artifact downloads follow [artifactOrigins]. Nothing else is
  /// overridden: `FLUTTER_STORAGE_BASE_URL`, `SHOREBIRD_ARTIFACT_BASE_URL`
  /// and `PUB_HOSTED_URL` keep their own, scoped meaning.
  Map<String, String> get flutterArtifactEnvironment {
    final origins = artifactOrigins;
    return switch (origins.mode) {
      ArtifactOriginMode.split => const {'SHOREBIRD_ORIGIN_MODE': 'split'},
      ArtifactOriginMode.legacyMirror => {
        'SHOREBIRD_ORIGIN_MODE': 'legacy-mirror',
        'FLUTTER_STORAGE_BASE_URL': origins.mirrorUrl!,
      },
    };
  }

  /// The value of the URL environment variable [name] without trailing
  /// slashes, or null when it is unset or empty.
  String? _urlOverride(String name) {
    final value = _environmentOverride(name);
    return value == null ? null : _trimTrailingSlashes(value);
  }

  static String _trimTrailingSlashes(String value) {
    var trimmed = value;
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  /// The git URL of the Shorebird Flutter fork: the
  /// `SHOREBIRD_FLUTTER_GIT_URL` environment variable when it is set,
  /// otherwise [defaultFlutterGitUrl].
  String get flutterGitUrl =>
      _environmentOverride('SHOREBIRD_FLUTTER_GIT_URL') ?? defaultFlutterGitUrl;

  /// The URL of the bundletool jar: the `SHOREBIRD_BUNDLETOOL_URL`
  /// environment variable when it is set, otherwise [defaultBundletoolUrl].
  String get bundletoolUrl =>
      _environmentOverride('SHOREBIRD_BUNDLETOOL_URL') ?? defaultBundletoolUrl;

  /// The value of the environment variable [name], or null when it is unset
  /// or empty.
  String? _environmentOverride(String name) {
    final value = platform.environment[name];
    return value == null || value.isEmpty ? null : value;
  }

  /// The base URL for the Shorebird code push server that overrides the default
  /// used by [CodePushClient]: the `SHOREBIRD_HOSTED_URL` environment
  /// variable when it is set, otherwise the [devEnvironment] server with
  /// `--dev` (see [isDevMode]), otherwise the `base_url` in shorebird.yaml. If
  /// none is provided, [CodePushClient] will use its default.
  Uri? get hostedUri {
    try {
      final baseUrl =
          _environmentOverride('SHOREBIRD_HOSTED_URL') ??
          (isDevMode
              ? devEnvironment?.hostedUrl
              : getShorebirdYaml()?.baseUrl) ??
          read(
            userConfigRef,
            orElse: () => UserConfig(
              file: File(p.join(configDirectory.path, 'config.json')),
            ),
          ).hostedUri?.toString() ??
          defaultHostedUrl;
      return _parseHostedUri(baseUrl);
    } on Exception {
      return Uri.parse(defaultHostedUrl);
    }
  }

  /// Saves SHOREBIRD_HOSTED_URL into the CLI user config when it is set.
  void persistHostedUriFromEnvironment() {
    final uri = _parseHostedUri(platform.environment['SHOREBIRD_HOSTED_URL']);
    if (uri == null) return;
    userConfig.setHostedUri(uri);
  }

  Uri? _parseHostedUri(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    return Uri.tryParse(value.trim());
  }

  /// Whether the CLI can prompt the user (`confirm`, `chooseOne`, `prompt`).
  ///
  /// Returns `false` when stdin is not a terminal, when stdout cannot render
  /// a prompt, when running on CI, or when the user has opted into
  /// non-interactive output via `--json`.
  ///
  /// Prompts need `stdout.hasTerminal` specifically: mason_logger's prompts
  /// throw `NoTerminalAttachedError` without it. That is stricter than
  /// `isInteractive`, which also accepts stdout redirected to `/dev/null` and
  /// PTYs with no window size, where spinners still work but prompts do not.
  bool get canAcceptUserInput =>
      stdin.hasTerminal && stdout.hasTerminal && !isRunningOnCI && !isJsonMode;

  /// Whether platform.environment indicates that we are running on a CI
  /// platform. This implementation is intended to behave similar to the Flutter
  /// tool's:
  /// https://github.com/flutter/flutter/blob/0c10e1ca54ae74043909059e2ff56bf5dd0c3d23/packages/flutter_tools/lib/src/base/bot_detector.dart#L48-L69
  bool get isRunningOnCI =>
      platform.environment['BOT'] == 'true'
      // https://docs.travis-ci.com/user/environment-variables/#Default-Environment-Variables
      ||
      platform.environment['TRAVIS'] == 'true' ||
      platform.environment['CONTINUOUS_INTEGRATION'] == 'true' ||
      platform.environment.containsKey('CI') // Travis and AppVeyor
      // https://www.appveyor.com/docs/environment-variables/
      ||
      platform.environment.containsKey('APPVEYOR')
      // https://cirrus-ci.org/guide/writing-tasks/#environment-variables
      ||
      platform.environment.containsKey('CIRRUS_CI')
      // https://docs.aws.amazon.com/codebuild/latest/userguide/build-env-ref-env-vars.html
      ||
      (platform.environment.containsKey('AWS_REGION') &&
          platform.environment.containsKey('CODEBUILD_INITIATOR'))
      // https://wiki.jenkins.io/display/JENKINS/Building+a+software+project#Buildingasoftwareproject-belowJenkinsSetEnvironmentVariables
      ||
      platform.environment.containsKey('JENKINS_URL')
      // https://help.github.com/en/actions/configuring-and-managing-workflows/using-environment-variables#default-environment-variables
      ||
      platform.environment.containsKey('GITHUB_ACTIONS')
      // https://learn.microsoft.com/en-us/azure/devops/pipelines/build/variables?view=azure-devops&tabs=yaml
      ||
      platform.environment.containsKey('TF_BUILD');
}
