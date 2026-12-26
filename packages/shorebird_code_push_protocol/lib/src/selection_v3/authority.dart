import 'dart:convert';

import 'ed25519.dart';
import 'wire.dart';

/// Public development roots which cannot authorize production.
const selectionV3DevelopmentRootIds = {
  'sha256:157f2b10ae226c8018d84b362337ebac589b3d8c3e5ebf56e301a895760b08e8',
  'sha256:34750f98bd59fcfc946da45aaabe933be154a4b5094e1c4abf42866505f3c97e',
  'sha256:4ecffcf1d02a6468e1f016e9c2507ca54d29830e803d1bf3052b6e22d47077a3',
  'sha256:7302c152e1883da63648525844fff567c61a4f0542f6b7948ca2e10d4f2a986d',
  'sha256:aea5e3ecea9aa2528a221cde9b78b93fe5cc1bac58ae2ca5c7b2323c4038718a',
  'sha256:bef60c6fb8ed0cee372bf3f5dee7a81e6ef562f6bddabdbb0612a04d087d5be5',
  'sha256:f966fc50ffde3e77aac041c4ecd7d049b9b3b0ef56740f365bb029b3a8a436bd',
};

const _rootDomain = 'open-shorebird.release-root-signature.v2:';
const _buildDomain = 'open-shorebird.release-delegations-signature.v2:';

SelectionV3Json _object(Object? value, Set<String> fields) {
  if (value is! SelectionV3Json ||
      value.length != fields.length ||
      !value.keys.every(fields.contains)) {
    throw const SelectionV3Exception(
      'trust_malformed',
      'release trust member set',
    );
  }
  return value;
}

int _positive(Object? value) {
  if (value is! int || value < 1) {
    throw const SelectionV3Exception(
      'trust_malformed',
      'release trust counter',
    );
  }
  return value;
}

final _utcSeconds = RegExp(
  r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$',
);
final _keyId = RegExp(r'^sha256:[a-f0-9]{64}$');

int _date(Object? value) {
  if (value is! String || !_utcSeconds.hasMatch(value)) {
    throw const SelectionV3Exception(
      'trust_malformed',
      'release trust date encoding',
    );
  }
  final date = DateTime.tryParse(value);
  if (date == null ||
      date.year < 1 ||
      date.toIso8601String().replaceFirst('.000Z', 'Z') != value) {
    throw const SelectionV3Exception(
      'trust_malformed',
      'invalid release trust date',
    );
  }
  return date.millisecondsSinceEpoch ~/ 1000;
}

final class _Key {
  const _Key(this.bytes, this.start, this.end);

  final List<int> bytes;
  final int? start;
  final int? end;
}

Map<String, _Key> _keys(Object? value, {required bool timed, int minimum = 0}) {
  if (value is! List<Object?> || value.length < minimum || value.length > 32) {
    throw const SelectionV3Exception(
      'trust_malformed',
      'release trust key list',
    );
  }
  final keys = <String, _Key>{};
  for (final item in value) {
    final fields = _object(item, {
      'key_id',
      'public_key',
      if (timed) ...{'not_before', 'not_after'},
    });
    final id = fields['key_id'];
    final raw = selectionV3Base64(fields['public_key'], 32, exact: 32);
    requireV3(
      id is String &&
          'sha256:${selectionV3Digest(raw)}' == id &&
          !keys.containsKey(id),
      'trust_malformed',
      'release trust public key ID',
    );
    requireV3(
      ed25519PublicKeyIsValid(raw),
      'trust_unverified',
      'invalid release trust point',
    );
    final start = timed ? _date(fields['not_before']) : null;
    final end = timed ? _date(fields['not_after']) : null;
    requireV3(
      start == null || start < end!,
      'trust_malformed',
      'invalid release trust key dates',
    );
    keys[id! as String] = _Key(raw, start, end);
  }
  return keys;
}

final class _LegacySigned {
  _LegacySigned(Object? value) {
    final object = validateSelectionV3Body('legacy-envelope', value);
    raw = selectionV3Base64(object['payload'], selectionV3TrustBytes);
    signatures = <String, List<int>>{};
    for (final entry in selectionV3Objects(object['signatures'])) {
      final id = entry['key_id']! as String;
      requireV3(
        !signatures.containsKey(id),
        'trust_malformed',
        'duplicate release trust signer',
      );
      signatures[id] = selectionV3Base64(entry['signature'], 64, exact: 64);
    }
  }

  late final List<int> raw;
  late final Map<String, List<int>> signatures;

  int count(String domain, _Root root) {
    final message = utf8.encode('$domain${selectionV3Digest(raw)}');
    return signatures.entries.where((entry) {
      final key = root.keys[entry.key];
      return key != null && ed25519Verify(key.bytes, message, entry.value);
    }).length;
  }
}

final class _Root {
  _Root(List<int> raw) : digest = selectionV3Digest(raw) {
    final fields = _object(
      decodeSelectionV3Json(
        raw,
        maximum: selectionV3TrustBytes,
        canonical: true,
      ),
      {
        'schema',
        'contract_version',
        'version',
        'threshold',
        'keys',
        'expires_at',
      },
    );
    requireV3(
      fields['schema'] == 'open-shorebird.release-root' &&
          fields['contract_version'] == 2,
      'trust_malformed',
      'release root schema',
    );
    version = _positive(fields['version']);
    threshold = _positive(fields['threshold']);
    expiresAt = _date(fields['expires_at']);
    keys = _keys(fields['keys'], timed: false, minimum: 1);
    requireV3(
      threshold <= keys.length,
      'trust_malformed',
      'release root threshold',
    );
  }

  final String digest;
  late final int version;
  late final int threshold;
  late final int expiresAt;
  late final Map<String, _Key> keys;
}

/// Authenticated P3 producer trust under an independent root pin.
final class SelectionV3Trust {
  SelectionV3Trust._(
    this.bundle,
    this._roots,
    this.buildVersion,
    this.buildDigest,
    this._issuedAt,
    this._expiresAt,
    this._buildRoles,
    this.revoked,
    this.history,
  );

  final SelectionV3Json bundle;
  final List<_Root> _roots;
  final int buildVersion;
  final String buildDigest;
  final int _issuedAt;
  final int _expiresAt;
  final Map<String, Map<String, _Key>> _buildRoles;
  final Set<String> revoked;
  final Map<String, String> history;

  _Root get _root => _roots.last;

  /// Enforces the exclusive upper windows on the root and build delegations.
  void checkCurrent(int now) => requireV3(
    now < _root.expiresAt && _issuedAt <= now && now < _expiresAt,
    'trust_expired',
    'issuing root or build delegations outside validity',
  );

  /// Ensures a new snapshot extends the entire previous root history.
  void checkPrefix(SelectionV3Trust older) {
    requireV3(
      _roots.length >= older._roots.length &&
          buildVersion >= older.buildVersion,
      'authority_rollback',
      'root or build delegations version decreased',
    );
    requireV3(
      older._roots.indexed.every(
            (item) => item.$2.digest == _roots[item.$1].digest,
          ) &&
          (buildVersion != older.buildVersion ||
              buildDigest == older.buildDigest),
      'authority_conflict',
      'root or build delegations history changed',
    );
  }

  /// Verifies a producer's build-manifest signature, optionally at publication.
  void verifyBuildManifest(
    String signer,
    List<int> manifest,
    List<int> signature, {
    int? at,
  }) {
    requireV3(
      !revoked.contains(signer),
      'manifest_signer_revoked',
      'revoked build signer',
    );
    final key = _buildRoles['build-manifest']![signer];
    if (key == null) {
      throw const SelectionV3Exception(
        'manifest_untrusted_signer',
        'unknown build signer',
      );
    }
    if (at != null) {
      checkCurrent(at);
      requireV3(
        key.start! <= at && at < key.end!,
        'signer_outside_window',
        'build signer window',
      );
    }
    final message = utf8.encode(
      'open-shorebird.build-manifest-signature.v2:${selectionV3Digest(manifest)}',
    );
    requireV3(
      ed25519Verify(key.bytes, message, signature),
      'manifest_untrusted_signer',
      'build signature failed',
    );
  }
}

/// Authenticates exact v2 trust payloads and both thresholds on every transition.
SelectionV3Trust verifySelectionV3Trust(
  Object? bundle,
  List<int> pin, {
  int minimum = 1,
  bool production = true,
}) {
  final object = validateSelectionV3Body('release-trust', bundle);
  requireV3(
    utf8.encode(encodeSelectionV3Json(object)).length <= selectionV3TrustBytes,
    'malformed',
    'release trust byte limit',
  );
  var root = _Root(pin);
  final roots = [root];
  for (final (index, item) in selectionV3Objects(
    object['root_chain'],
  ).indexed) {
    final signed = _LegacySigned(item);
    final next = _Root(signed.raw);
    if (index == 0 && next.digest == root.digest) {
      requireV3(
        signed.count(_rootDomain, root) >= root.threshold,
        'trust_unverified',
        'pinned root envelope threshold',
      );
      continue;
    }
    requireV3(
      next.version == root.version + 1 &&
          signed.count(_rootDomain, root) >= root.threshold &&
          signed.count(_rootDomain, next) >= next.threshold,
      'trust_unverified',
      'root transition history or threshold',
    );
    roots.add(next);
    root = next;
  }
  final rootIds = roots.expand((entry) => entry.keys.keys).toSet();
  requireV3(
    !production || rootIds.intersection(selectionV3DevelopmentRootIds).isEmpty,
    'trust_development',
    'production rejects development roots',
  );
  final signed = _LegacySigned(object['delegations']);
  final delegations = _object(
    decodeSelectionV3Json(
      signed.raw,
      maximum: selectionV3TrustBytes,
      canonical: true,
    ),
    {
      'schema',
      'contract_version',
      'version',
      'root_version',
      'issued_at',
      'expires_at',
      'roles',
      'revoked_key_ids',
    },
  );
  requireV3(
    delegations['schema'] == 'open-shorebird.release-delegations' &&
        delegations['contract_version'] == 2,
    'trust_malformed',
    'build delegations schema',
  );
  final version = _positive(delegations['version']);
  requireV3(
    _positive(delegations['root_version']) == root.version &&
        signed.count(_buildDomain, root) >= root.threshold,
    'trust_unverified',
    'build delegations threshold',
  );
  requireV3(
    version >= minimum,
    'trust_rollback',
    'build delegations version below pin floor',
  );
  final issuedAt = _date(delegations['issued_at']);
  final expiresAt = _date(delegations['expires_at']);
  requireV3(
    issuedAt < expiresAt,
    'trust_malformed',
    'invalid build delegation dates',
  );
  final revokedValues = delegations['revoked_key_ids'];
  if (revokedValues is! List<Object?> ||
      !revokedValues.every((item) => item is String && _keyId.hasMatch(item)) ||
      revokedValues.toSet().length != revokedValues.length) {
    throw const SelectionV3Exception(
      'trust_malformed',
      'invalid build revocation list',
    );
  }
  final revoked = revokedValues.cast<String>().toSet();
  final roleFields = _object(delegations['roles'], {
    'build-manifest',
    'artifact-catalog',
  });
  final buildRoles = <String, Map<String, _Key>>{
    for (final entry in roleFields.entries)
      entry.key: _keys(
        entry.value,
        timed: true,
        minimum: entry.key == 'build-manifest' ? 1 : 0,
      ),
  };
  final history = <String, String>{for (final id in rootIds) id: 'root'};
  for (final role in buildRoles.entries) {
    for (final id in role.value.keys) {
      requireV3(
        !history.containsKey(id) && !revoked.contains(id),
        'trust_malformed',
        'conflicting or revoked build signing role',
      );
      history[id] = role.key;
    }
  }
  return SelectionV3Trust._(
    object,
    roots,
    version,
    selectionV3Digest(signed.raw),
    issuedAt,
    expiresAt,
    buildRoles,
    revoked,
    history,
  );
}

Object? _subset(SelectionV3Json value, Set<String> fields) => {
  for (final name in fields) name: value[name],
};

bool _same(Object? left, Object? right) =>
    encodeSelectionV3Json(left) == encodeSelectionV3Json(right);

int _seconds(SelectionV3Json value, String key) =>
    int.parse(value[key]! as String);

/// A verified root-authorized selection protocol 3 release.
final class SelectionV3Authority {
  SelectionV3Authority._(this.trust, this.envelope, this.signed);

  final SelectionV3Trust trust;
  final SelectionV3Json envelope;
  final SelectionV3Signed signed;

  String get generation => signed.payload['generation']! as String;
  String get digest => signed.digest;
  SelectionV3Json get release => selectionV3Object(signed.payload['release']);
  Map<String, SelectionV3Json> get targets => {
    for (final target in selectionV3Objects(signed.payload['targets']))
      selectionV3TargetId(release, target): target,
  };
  Map<String, String> get history => {
    for (final item in selectionV3Objects(signed.payload['role_history']))
      item['key_id']! as String: item['role']! as String,
  };
  Set<String> get revoked =>
      (signed.payload['revoked_key_ids']! as List<Object?>)
          .cast<String>()
          .toSet();

  SelectionV3Json get preconditions => {
    'expected_generation': generation,
    'expected_delegation_sha256': digest,
  };

  void checkCurrent(int now) {
    trust.checkCurrent(now);
    requireV3(
      _seconds(signed.payload, 'issued_at') <= now &&
          now < _seconds(signed.payload, 'expires_at'),
      'trust_expired',
      'update delegation outside validity',
    );
  }

  /// Compare signed root/build/history data to independently observed trust.
  void checkObserved(SelectionV3Trust observed) {
    trust.checkPrefix(observed);
    final known = history;
    requireV3(
      observed.history.entries.every(
        (entry) => known[entry.key] == entry.value,
      ),
      'signer_role',
      'observed root or build/catalog role missing or changed',
    );
    requireV3(
      revoked.containsAll(observed.revoked),
      'signer_revoked',
      'omitted build/catalog revocation',
    );
  }

  /// Returns the artifact signer's independently verified public key.
  List<int> artifactKey(String id, Iterable<int> times) {
    requireV3(
      !revoked.contains(id),
      'signer_revoked',
      'artifact signing key revoked',
    );
    final roles = selectionV3Object(signed.payload['roles']);
    final key = selectionV3Objects(
      roles['patch-artifact'],
    ).where((entry) => entry['key_id'] == id).firstOrNull;
    if (key == null) {
      throw const SelectionV3Exception(
        'signer_role',
        'key absent from active artifact role',
      );
    }
    requireV3(
      times.every(
        (at) =>
            _seconds(key, 'not_before') <= at &&
            at < _seconds(key, 'not_after'),
      ),
      'signer_outside_window',
      'artifact key outside validity',
    );
    return selectionV3Base64(key['public_key'], 32, exact: 32);
  }
}

/// Verifies a root threshold and the signed immutable release vector.
SelectionV3Authority verifySelectionV3Authority({
  required Object? trust,
  required Object? delegation,
  required List<int> pin,
  required int now,
  int minimum = 1,
  bool production = true,
  bool live = true,
  SelectionV3Json? expectedRelease,
  SelectionV3Authority? previous,
  Iterable<SelectionV3Trust> observed = const [],
}) {
  final signed = openSelectionV3Signed('update-delegation', delegation);
  final verified = verifySelectionV3Trust(
    trust,
    pin,
    minimum: minimum,
    production: production,
  );
  final root = verified._root;
  final payload = signed.payload;
  requireV3(
    payload['root_version'] == '${root.version}' &&
        payload['root_sha256'] == root.digest &&
        payload['build_delegations_version'] == '${verified.buildVersion}' &&
        payload['build_delegations_sha256'] == verified.buildDigest,
    'trust_unverified',
    'update delegation trust binding',
  );
  final message = signed.message;
  requireV3(
    signed.signatures.length >= root.threshold &&
        signed.signatures.entries.every((entry) {
          final key = root.keys[entry.key];
          return key != null && ed25519Verify(key.bytes, message, entry.value);
        }),
    'trust_unverified',
    'update delegation threshold signature',
  );
  final issuedAt = _seconds(payload, 'issued_at');
  requireV3(issuedAt <= now, 'trust_expired', 'future update delegation');
  verified.checkCurrent(issuedAt);
  final authority = SelectionV3Authority._(
    verified,
    selectionV3Object(delegation),
    signed,
  );
  if (live) authority.checkCurrent(now);
  requireV3(
    expectedRelease == null || _same(authority.release, expectedRelease),
    'scope_mismatch',
    'release identity',
  );
  for (final bundle in [verified, ...observed]) {
    authority.checkObserved(bundle);
  }
  requireV3(
    verified._buildRoles.values.every(
      (keys) => !keys.keys.any(authority.revoked.contains),
    ),
    'signer_revoked',
    'revoked key was redelegated',
  );
  if (previous != null) {
    requireV3(
      _same(previous.release, authority.release),
      'scope_mismatch',
      'release changed',
    );
    final generation = int.parse(authority.generation);
    requireV3(
      generation >= int.parse(previous.generation),
      'authority_rollback',
      'generation decreased',
    );
    requireV3(
      authority.generation != previous.generation ||
          authority.digest == previous.digest,
      'authority_conflict',
      'same generation with different payload',
    );
    verified.checkPrefix(previous.trust);
    final targets = authority.targets;
    final history = authority.history;
    requireV3(
      previous.targets.entries.every(
        (entry) => _same(targets[entry.key], entry.value),
      ),
      'scope_mismatch',
      'previous target removed or changed',
    );
    requireV3(
      previous.history.entries.every(
        (entry) => history[entry.key] == entry.value,
      ),
      'signer_role',
      'historical key role removed or changed',
    );
    requireV3(
      authority.revoked.containsAll(previous.revoked),
      'signer_revoked',
      'revocation removed',
    );
  }
  return authority;
}

/// Maps verified target IDs to their immutable server artifact associations.
Map<String, SelectionV3Json> verifySelectionV3Associations(
  SelectionV3Authority authority,
  Object? associations,
) {
  final targets = authority.targets;
  final entries = [
    for (final entry in selectionV3Objects(associations))
      validateSelectionV3Body('target-uploads', entry),
  ];
  requireV3(
    entries.length == targets.length &&
        entries.indexed.every((item) {
          final (index, entry) = item;
          final id = targets.keys.elementAt(index);
          return entry['target_id'] == id &&
              (entry['supplement_artifact_id'] == null) ==
                  (targets[id]!['supplement'] == null);
        }),
    'scope_mismatch',
    'immutable editor target association',
  );
  return {
    for (final entry in entries) entry['target_id']! as String: entry,
  };
}

const selectionV3TargetScopeFields = {
  'platform',
  'arch',
  'runtime_profile',
  'base_artifact_hash',
  'host_abi_hash',
};

/// Verifies the exact statement, independent artifact role and bound target.
SelectionV3Signed verifySelectionV3Statement(
  Object? envelope,
  SelectionV3Authority authority,
  int now, {
  int nativeLimit = selectionV3NativeBytes,
  bool registering = false,
  bool live = true,
}) {
  final signed = openSelectionV3Signed('patch-artifact', envelope);
  final payload = signed.payload;
  final target = authority.targets[payload['target_id']];
  requireV3(
    target != null &&
        _same(authority.release, payload['release']) &&
        _same(
          _subset(payload, selectionV3TargetScopeFields),
          _subset(target, selectionV3TargetScopeFields),
        ),
    'scope_mismatch',
    'artifact release or target',
  );
  if (selectionV3UsesTransportEncryption(payload['runtime_profile'])) {
    validateSelectionV3Blob(
      selectionV3Object(payload['artifact']),
      nativeLimit,
    );
  }
  final issued = _seconds(payload, 'issued_at');
  requireV3(issued <= now, 'trust_expired', 'future artifact issuance');
  if (registering) authority.checkCurrent(issued);
  if (live) authority.checkCurrent(now);
  final id = signed.signatures.keys.single;
  final key = authority.artifactKey(id, [issued, if (live) now]);
  requireV3(
    ed25519Verify(key, signed.message, signed.signatures[id]!),
    'artifact_unapproved',
    'artifact role signature',
  );
  return signed;
}
