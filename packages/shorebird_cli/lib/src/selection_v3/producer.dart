import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/security_profile.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';

const v3ProtocolVariable = 'SHOREBIRD_SELECTION_PROTOCOL';
const v3IssuerVariable = 'SHOREBIRD_UPDATE_AUTHORITY_ISSUER';
const v3PolicyVariable = 'SHOREBIRD_UPDATE_ROLE_POLICY';
const v3ArtifactSignerVariable = 'SHOREBIRD_PATCH_ARTIFACT_SIGNER';
const v3ArtifactSignerIdVariable = 'SHOREBIRD_PATCH_ARTIFACT_SIGNER_KEY_ID';

int get v3Now => clock.now().millisecondsSinceEpoch ~/ 1000;

/// Immutable producer trust, sourced from the authenticated local toolchain.
final class V3Producer {
  V3Producer._(this.toolchain, this.pin, this.trust);

  factory V3Producer.load() {
    final toolchain = toolchainSecurity;
    requireV3(
      toolchain.profile.isHardened &&
          !toolchain.developmentExceptions &&
          shorebirdEnv.artifactOrigins.mode != ArtifactOriginMode.legacyMirror,
      'trust_unverified',
      'the installed toolchain is not an authenticated production producer',
    );
    final pin = selectionV3Base64(toolchain.releaseRoot, selectionV3TrustBytes);
    final path = platform.environment[releaseTrustEnvironmentVariable];
    requireV3(
      path != null && path.isNotEmpty,
      'trust_unverified',
      'configure $releaseTrustEnvironmentVariable',
    );
    final file = File(path!);
    final trust = verifySelectionV3Trust(
      decodeSelectionV3Json(
        readV3File(file, selectionV3TrustBytes),
        maximum: selectionV3TrustBytes,
      ),
      pin,
      minimum: toolchain.minDelegationsVersion,
    )..checkCurrent(v3Now);
    return V3Producer._(toolchain, pin, trust);
  }

  final ToolchainSecurity toolchain;
  final List<int> pin;
  final SelectionV3Trust trust;

  SelectionV3Json release(String appId, String version) =>
      validateSelectionV3Body(
        'release',
        {
          'app_id': appId,
          'release_version': version,
          'toolchain_id': toolchain.toolchainId,
          'security_profile': toolchain.profile.value,
          'diversification_profile_id': toolchain.diversificationProfileId,
        },
      );

  /// Checks service metadata against the local producer before installing tools.
  static void checkRevision(Release release) => requireV3(
    release.selectionProtocol == 3 &&
        release.flutterRevision == shorebirdEnv.flutterRevision,
    'scope_mismatch',
    'release protocol or Flutter revision differs from the authenticated producer',
  );

  SelectionV3Authority verifyAuthority(
    SelectionV3Json editorResponse,
    SelectionV3Json release, {
    SelectionV3Authority? previous,
    bool live = true,
    bool observeProducer = true,
  }) => verifySelectionV3Authority(
    trust: editorResponse['trust'],
    delegation: editorResponse['delegation'],
    pin: pin,
    now: v3Now,
    minimum: toolchain.minDelegationsVersion,
    expectedRelease: release,
    previous: previous,
    live: live,
    observed: [if (observeProducer) trust],
  );

  V3ArtifactSigner artifactSigner(SelectionV3Authority authority) {
    final keyId = platform.environment[v3ArtifactSignerIdVariable];
    requireV3(
      keyId != null,
      'signer_role',
      'configure $v3ArtifactSignerIdVariable',
    );
    authority.artifactKey(keyId!, [v3Now]);
    final argv = v3Command(v3ArtifactSignerVariable, required: true)!;
    return V3ArtifactSigner._(keyId, argv);
  }
}

/// Checks the source itself before signing and preserves the original content
/// timestamp in the interpreter envelope. The statement's cap floors it to the
/// UTC second so a grant cannot extend even a fractional content deadline.
String? validateV3ContentExpiry(String? value) {
  if (value == null) return null;
  final prefix = RegExp(
    r'^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.[0-9]{1,9})?Z$',
  ).firstMatch(value);
  requireV3(
    prefix != null,
    'artifact_unapproved',
    'content expiry must be a UTC timestamp',
  );
  final timestamp = '${prefix![1]}Z';
  final at = DateTime.tryParse(timestamp);
  requireV3(
    at != null &&
        at.millisecondsSinceEpoch >= 0 &&
        at.toIso8601String().replaceFirst('.000Z', 'Z') == timestamp,
    'artifact_unapproved',
    'invalid content expiry',
  );
  return '${at!.millisecondsSinceEpoch ~/ 1000}';
}

List<int> readV3File(File file, int maximum) {
  final handle = file.openSync();
  try {
    final bytes = handle.readSync(maximum + 1);
    requireV3(
      bytes.length <= maximum,
      'malformed',
      'publication input exceeds byte limit',
    );
    return bytes;
  } finally {
    handle.closeSync();
  }
}

List<String>? v3Command(String setting, {bool required = false}) {
  final configured = platform.environment[setting];
  if (configured == null || configured.isEmpty) {
    requireV3(!required, 'signer_role', 'configure $setting');
    return null;
  }
  final value = decodeSelectionV3Json(utf8.encode(configured), maximum: 8192);
  if (value is! List<Object?> ||
      value.isEmpty ||
      !value.every((arg) => arg is String && arg.isNotEmpty)) {
    throw SelectionV3Exception(
      'malformed',
      '$setting must be an argv JSON array',
    );
  }
  final argv = value.cast<String>();
  final file = File(argv.first);
  requireV3(
    file.absolute.path == file.path &&
        file.existsSync() &&
        (platform.isWindows || file.statSync().mode & 0x49 != 0),
    'signer_role',
    '$setting must use an absolute executable path',
  );
  return argv;
}

Map<String, String>? _minimalSignerEnvironment() {
  if (!platform.isWindows) return null;
  // On Windows, passing an empty environment with includeParentEnvironment:
  // false fails CreateProcessW (and omits SYSTEMROOT/TEMP required by Win32
  // DLLs and Python). Forward only non-credential OS bootstrap variables so
  // publisher tokens and secrets are never inherited by the signer.
  const allowed = <String>{
    'SYSTEMROOT',
    'WINDIR',
    'COMSPEC',
    'TEMP',
    'TMP',
    'SYSTEMDRIVE',
    'OS',
    'PROCESSOR_ARCHITECTURE',
    'NUMBER_OF_PROCESSORS',
  };
  final env = <String, String>{};
  for (final entry in platform.environment.entries) {
    if (allowed.contains(entry.key.toUpperCase())) {
      env[entry.key] = entry.value;
    }
  }
  return env;
}

/// Runs a configured signer without inheriting the publisher's credentials.
/// Failure messages carry neither process output nor signing input.
Future<List<int>> runV3Signer(
  List<String> argv,
  List<String> arguments, {
  required int maximum,
}) async {
  final Process child;
  try {
    child = await Process.start(
      argv.first,
      [...argv.skip(1), ...arguments],
      environment: _minimalSignerEnvironment(),
      includeParentEnvironment: false,
    );
  } on ProcessException {
    throw const SelectionV3Exception(
      'signer_role',
      'could not run the configured signer',
    );
  }
  final deadline = Timer(const Duration(minutes: 5), child.kill);
  final stderr = child.stderr.drain<void>();
  final bytes = BytesBuilder(copy: false);
  try {
    await child.stdin.close();
    await for (final chunk in child.stdout) {
      requireV3(
        bytes.length + chunk.length <= maximum,
        'malformed',
        'signer response exceeds byte limit',
      );
      bytes.add(chunk);
    }
    await stderr;
    requireV3(
      await child.exitCode == 0,
      'signer_role',
      'the configured signer refused the request',
    );
    return bytes.takeBytes();
  } finally {
    deadline.cancel();
    child.kill();
  }
}

/// An external signer restricted to the verified patch artifact role.
final class V3ArtifactSigner {
  const V3ArtifactSigner._(this.id, this._argv);

  final String id;
  final List<String> _argv;

  Future<SelectionV3Json> sign(SelectionV3Json statement) async {
    validateSelectionV3Body('patch-artifact', statement);
    final payload = utf8.encode(encodeSelectionV3Json(statement));
    requireV3(
      payload.length <= 8192,
      'malformed',
      'artifact statement exceeds byte limit',
    );
    final message = selectionV3SigningMessage(
      'patch-artifact',
      selectionV3Digest(payload),
    );
    final result = await runV3Signer(
      _argv,
      [
        '--role',
        'patch-artifact',
        '--key-id',
        id,
        '--message',
        ascii.decode(message),
      ],
      maximum: 128,
    );
    final signature = utf8.decode(result).trim();
    selectionV3Base64(signature, 64, exact: 64);
    return {
      'payload': base64.encode(payload),
      'signatures': [
        {'key_id': id, 'signature': signature},
      ],
    };
  }
}
