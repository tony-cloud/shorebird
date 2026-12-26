import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'ed25519.dart';

part 'wire_shapes.dart';

/// A closed selection protocol 3 JSON object.
typedef SelectionV3Json = Map<String, Object?>;

/// Maximum byte sizes for protocol 3.
const selectionV3ControlBytes = 256 * 1024;
const selectionV3TrustBytes = 32 * 1024;
const selectionV3AdmissionBytes = 4 * 1024 * 1024;
const selectionV3YamlBytes = 80 * 1024;
const selectionV3PatchBytes = 128 * 1024 * 1024;
const selectionV3NativeBytes = 512 * 1024 * 1024;
const selectionV3PackageBytes = 2 * 1024 * 1024 * 1024;

/// A protocol refusal. The message describes a field or invariant and carries
/// no untrusted body text.
final class SelectionV3Exception implements FormatException {
  const SelectionV3Exception(this.code, this.message);

  final String code;

  @override
  final String message;

  @override
  int? get offset => null;

  @override
  Object? get source => null;

  @override
  String toString() => 'Selection protocol 3 ($code): $message';
}

void requireV3(bool condition, String code, String message) {
  if (!condition) throw SelectionV3Exception(code, message);
}

void _malformedUnless(bool condition, String message) {
  requireV3(condition, 'malformed', message);
}

bool _validString(String text) {
  final units = text.codeUnits;
  for (var index = 0; index < units.length; index++) {
    final unit = units[index];
    if (unit <= 31 || unit == 127 || (unit >= 0xdc00 && unit <= 0xdfff)) {
      return false;
    }
    if (unit >= 0xd800 && unit <= 0xdbff) {
      index++;
      if (index == units.length ||
          units[index] < 0xdc00 ||
          units[index] > 0xdfff) {
        return false;
      }
    }
  }
  return true;
}

final class _Tokens {
  _Tokens(this.text);

  final String text;
  var offset = 0;

  String get _next {
    while (offset < text.length && ' \r\n\t'.contains(text[offset])) {
      offset++;
    }
    return offset == text.length ? '' : text[offset];
  }

  void _take(String token) {
    _malformedUnless(_next == token, 'invalid JSON separator');
    offset++;
  }

  String _string() {
    final start = offset;
    _take('"');
    while (offset < text.length) {
      if (text[offset++] == '"') {
        try {
          final value = jsonDecode(text.substring(start, offset)) as String;
          _malformedUnless(_validString(value), 'invalid Unicode string');
          return value;
        } on FormatException {
          throw const SelectionV3Exception('malformed', 'invalid JSON string');
        }
      }
      if (text[offset - 1] == r'\') offset++;
    }
    throw const SelectionV3Exception('malformed', 'unterminated JSON string');
  }

  Object? value([int depth = 0]) {
    switch (_next) {
      case '{':
        _malformedUnless(depth < 16, 'JSON depth exceeds 16');
        _take('{');
        final result = <String, Object?>{};
        if (_next != '}') {
          while (true) {
            // Check the decoded key before adding the value to the object.
            // This treats "a" and "\u0061" as the same member.
            _next;
            final key = _string();
            _malformedUnless(!result.containsKey(key), 'duplicate JSON member');
            _take(':');
            result[key] = value(depth + 1);
            if (_next != ',') break;
            _take(',');
          }
        }
        _take('}');
        return result;
      case '[':
        _malformedUnless(depth < 16, 'JSON depth exceeds 16');
        _take('[');
        final result = <Object?>[];
        if (_next != ']') {
          while (true) {
            result.add(value(depth + 1));
            if (_next != ',') break;
            _take(',');
          }
        }
        _take(']');
        return result;
      case '"':
        return _string();
      default:
        final match = _literal.matchAsPrefix(text, offset);
        if (match == null) {
          throw const SelectionV3Exception('malformed', 'invalid JSON token');
        }
        offset = match.end;
        return switch (match[0]!) {
          'true' => true,
          'false' => false,
          'null' => null,
          final literal => _integer(literal),
        };
    }
  }

  static final _literal = RegExp(r'-?(?:0|[1-9][0-9]*)|true|false|null');

  int _integer(String literal) {
    final value = int.tryParse(literal);
    if (literal == '-0' || literal.length > 19 || value == null) {
      throw const SelectionV3Exception('malformed', 'invalid JSON integer');
    }
    return value;
  }
}

/// Decodes bounded UTF-8 JSON without losing duplicate or invalid tokens.
Object? decodeSelectionV3Json(
  List<int> bytes, {
  int maximum = selectionV3ControlBytes,
  bool canonical = false,
}) {
  _malformedUnless(bytes.length <= maximum, 'JSON byte limit');
  _malformedUnless(
    bytes.length < 3 ||
        bytes[0] != 0xef ||
        bytes[1] != 0xbb ||
        bytes[2] != 0xbf,
    'JSON byte order mark',
  );
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    throw const SelectionV3Exception('malformed', 'invalid UTF-8');
  }
  final tokens = _Tokens(text);
  final value = tokens.value();
  _malformedUnless(tokens._next.isEmpty, 'trailing JSON data');
  _malformedUnless(
    !canonical || encodeSelectionV3Json(value) == text,
    'noncanonical JSON payload',
  );
  return value;
}

/// Canonical signed JSON text. U+2028, U+2029 and non-ASCII characters are
/// retained literally, with no normalization.
String encodeSelectionV3Json(Object? value) {
  String string(String text) {
    _malformedUnless(_validString(text), 'invalid Unicode string');
    return '"${text.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
  }

  return switch (value) {
    final Map<String, Object?> fields =>
      '{${(fields.keys.toList()..sort()).map((key) => '${string(key)}:${encodeSelectionV3Json(fields[key])}').join(',')}}',
    final List<Object?> items =>
      '[${items.map(encodeSelectionV3Json).join(',')}]',
    final String text => string(text),
    int() || bool() || null => '$value',
    _ => throw const SelectionV3Exception('malformed', 'unsupported JSON type'),
  };
}

/// The unprefixed SHA-256 of exact bytes.
String selectionV3Digest(List<int> bytes) => sha256.convert(bytes).toString();

/// The unprefixed SHA-256 of canonical JSON.
String selectionV3JsonDigest(Object? value) =>
    selectionV3Digest(utf8.encode(encodeSelectionV3Json(value)));

/// Canonical standard base64 or, with [url], unpadded base64url.
List<int> selectionV3Base64(
  Object? value,
  int maximum, {
  int? exact,
  bool url = false,
}) {
  if (value is! String || value.length > 4 * ((maximum + 2) ~/ 3)) {
    throw const SelectionV3Exception('malformed', 'invalid base64 length');
  }
  final List<int> bytes;
  try {
    bytes = url
        ? base64Url.decode(base64Url.normalize(value))
        : base64.decode(value);
  } on FormatException {
    throw const SelectionV3Exception('malformed', 'invalid base64 encoding');
  }
  final encoded = url
      ? base64Url.encode(bytes).replaceAll('=', '')
      : base64.encode(bytes);
  _malformedUnless(
    encoded == value &&
        bytes.length <= maximum &&
        (exact == null || bytes.length == exact),
    'noncanonical base64 or incorrect decoded length',
  );
  return bytes;
}

/// HTTPS transport URL supplied by a verified service.
Uri selectionV3HttpsUrl(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.authority.contains('@') ||
      value.contains('#') ||
      value.contains(r'\') ||
      RegExp(r'\s').hasMatch(value) ||
      uri.port <= 0 ||
      uri.port > 65535 ||
      utf8.encode(value).length > 8192) {
    throw const SelectionV3Exception('malformed', 'invalid HTTPS URL');
  }
  return uri;
}

sealed class _Shape {
  const _Shape();
  void check(Object? value, String path);
}

final class _Reference extends _Shape {
  const _Reference(this.kind);
  final String kind;

  @override
  void check(Object? value, String path) => _shapes[kind]!.check(value, path);
}

final class _Nullable extends _Shape {
  const _Nullable(this.wrapped);
  final _Shape wrapped;

  @override
  void check(Object? value, String path) {
    if (value != null) wrapped.check(value, path);
  }
}

final class _Literal extends _Shape {
  const _Literal(this.literal);
  final Object literal;

  @override
  void check(Object? value, String path) => _malformedUnless(
    value.runtimeType == literal.runtimeType && value == literal,
    '$path literal',
  );
}

final class _Enum extends _Shape {
  const _Enum(this.values);
  final Set<String> values;

  @override
  void check(Object? value, String path) =>
      _malformedUnless(values.contains(value), '$path enum');
}

final class _Text extends _Shape {
  const _Text(this.pattern, this.minimum, this.maximum);
  final String pattern;
  final int minimum;
  final int maximum;

  static final _patterns = <String, RegExp>{};

  @override
  void check(Object? value, String path) {
    if (value is! String || !_validString(value)) {
      throw SelectionV3Exception('malformed', '$path string');
    }
    final size = utf8.encode(value).length;
    final match = _patterns
        .putIfAbsent(pattern, () => RegExp(pattern))
        .matchAsPrefix(value);
    _malformedUnless(
      size >= minimum && size <= maximum && match?.end == value.length,
      '$path string encoding',
    );
  }
}

final class _Array extends _Shape {
  const _Array(this.item, this.minimum, this.maximum);
  final _Shape item;
  final int minimum;
  final int maximum;

  @override
  void check(Object? value, String path) {
    if (value is! List<Object?> ||
        value.length < minimum ||
        value.length > maximum) {
      throw SelectionV3Exception('malformed', '$path array length');
    }
    for (final field in value) {
      item.check(field, '$path[]');
    }
  }
}

final class _Object extends _Shape {
  const _Object(this.fields, {this.optional = const {}});
  final Map<String, _Shape> optional;
  final Map<String, _Shape> fields;

  @override
  void check(Object? value, String path) {
    if (value is! SelectionV3Json ||
        !fields.keys.every(value.containsKey) ||
        !value.keys.every(
          (key) => fields.containsKey(key) || optional.containsKey(key),
        )) {
      throw SelectionV3Exception('malformed', '$path member set');
    }
    for (final MapEntry(:key, value: shape) in fields.entries) {
      shape.check(value[key], '$path.$key');
    }
    for (final MapEntry(:key, value: shape) in optional.entries) {
      if (value.containsKey(key)) shape.check(value[key], '$path.$key');
    }
  }
}

/// Extract a known field after validating its closed wrapper.
SelectionV3Json selectionV3Object(Object? value) {
  if (value is! SelectionV3Json) {
    throw const SelectionV3Exception('malformed', 'expected JSON object');
  }
  return value;
}

List<SelectionV3Json> selectionV3Objects(Object? value) {
  if (value is! List<Object?>) {
    throw const SelectionV3Exception('malformed', 'expected JSON object array');
  }
  return [for (final item in value) selectionV3Object(item)];
}

int _number(SelectionV3Json value, String key) =>
    int.parse(value[key]! as String);

void _zeroPair(Object? count, Object? digest) {
  _malformedUnless((count == '0') == (digest == null), 'invalid zero sentinel');
}

void _prior(SelectionV3Json value) {
  _zeroPair(value['generation'], value['delegation_sha256']);
  _zeroPair(value['epoch'], value['grant_sha256']);
  _malformedUnless(
    value['generation'] != '0' || value['epoch'] == '0',
    'epoch without generation',
  );
}

void _question(SelectionV3Json value) {
  _target(value);
  _profile(value);
  _nativeProfile(value, value);
  _prior(selectionV3Object(value['prior']));
}

void _challenge(SelectionV3Json value, {required bool issued}) {
  _zeroPair(value['epoch'], value['grant_sha256']);
  final enrolling = value['action'] == 'enroll';
  _malformedUnless(
    (value['epoch'] == '0') == enrolling,
    'invalid enrollment epoch',
  );
  if (enrolling) {
    requireV3(
      value['requested_key_id'] == value['installation_key_id'],
      'challenge_invalid',
      'enrollment key binding',
    );
  } else if (value['action'] == 'native-key') {
    selectionV3Base64(value['requested_key_id'], 12, exact: 12, url: true);
  }
  if (issued) {
    final origin = value['audience']! as String;
    final uri = selectionV3HttpsUrl(origin);
    _malformedUnless(origin == uri.origin, 'noncanonical challenge audience');
    selectionV3Base64(value['nonce'], 32, exact: 32);
  }
}

void _interval(SelectionV3Json value, String start, String end) {
  _malformedUnless(
    value[end] == null || _number(value, start) < _number(value, end),
    'empty time interval',
  );
}

bool _ordered(Iterable<String> values) {
  String? last;
  for (final value in values) {
    if (last != null && last.compareTo(value) >= 0) return false;
    last = value;
  }
  return true;
}

void _profile(SelectionV3Json value) => requireV3(
  (value['security_profile'] == 'hardened-diversified') ==
      (value['diversification_profile_id'] != null),
  'scope_mismatch',
  'diversification profile',
);

/// Profiles that use the native transport key and artifact byte ceiling.
bool selectionV3UsesTransportEncryption(Object? runtimeProfile) =>
    runtimeProfile == 'native-aot' || runtimeProfile == 'ios-aot-link';

/// The signed artifact format for an immutable release runtime profile.
String selectionV3ArtifactFormat(Object? runtimeProfile) =>
    switch (runtimeProfile) {
      'native-aot' => 'native-aot-image-v1',
      'ios-aot-link' => 'ios-aot-link-vmcode-v1',
      'interpreter-body' ||
      'interpreter-structural' ||
      'interpreter-full' => 'open-aot-vmcode-encrypted-v1',
      _ => throw const SelectionV3Exception('malformed', 'runtime profile'),
    };

void _target(SelectionV3Json value) {
  requireV3(
    (value['host_abi_hash'] != null) ==
        (value['runtime_profile'] == 'interpreter-full'),
    'scope_mismatch',
    'runtime host ABI',
  );
  if (value['runtime_profile'] == 'ios-aot-link') {
    requireV3(
      value['platform'] == 'ios' &&
          value['arch'] == 'aarch64' &&
          (!value.containsKey('supplement') || value['supplement'] != null),
      'scope_mismatch',
      'iOS AOT link target or supplement',
    );
  }
}

void _nativeProfile(SelectionV3Json release, SelectionV3Json target) =>
    requireV3(
      !selectionV3UsesTransportEncryption(target['runtime_profile']) ||
          release['security_profile'] == 'hardened',
      'scope_mismatch',
      'native profile',
    );

/// Checks a blob size against the limit for its use.
void validateSelectionV3Blob(SelectionV3Json value, int limit) {
  _malformedUnless(_number(value, 'size') <= limit, 'blob size exceeds limit');
}

void _delegation(SelectionV3Json value) {
  final release = selectionV3Object(value['release']);
  _profile(release);
  _interval(value, 'issued_at', 'expires_at');
  final targets = selectionV3Objects(value['targets']);
  _malformedUnless(
    _ordered(targets.map((e) => "${e['platform']}/${e['arch']}")),
    'target list order or uniqueness',
  );
  for (final target in targets) {
    _target(target);
    _nativeProfile(release, target);
    validateSelectionV3Blob(
      selectionV3Object(target['primary']),
      selectionV3PackageBytes,
    );
    if (target['supplement'] case final SelectionV3Json supplement) {
      validateSelectionV3Blob(supplement, selectionV3PackageBytes);
    }
  }
  final history = selectionV3Objects(value['role_history']);
  final revoked = (value['revoked_key_ids']! as List<Object?>).cast<String>();
  _malformedUnless(
    _ordered(history.map((entry) => entry['key_id']! as String)) &&
        _ordered(revoked),
    'history or revocation order or uniqueness',
  );
  final roleById = {
    for (final entry in history) entry['key_id']: entry['role'],
  };
  requireV3(
    revoked.every(roleById.containsKey),
    'signer_role',
    'revoked key missing historical role',
  );
  final roles = selectionV3Object(value['roles']);
  var total = 0;
  for (final MapEntry(key: role, :value) in roles.entries) {
    final keys = selectionV3Objects(value);
    total += keys.length;
    _malformedUnless(
      _ordered(keys.map((entry) => entry['key_id']! as String)),
      'role key order or uniqueness',
    );
    for (final key in keys) {
      _interval(key, 'not_before', 'not_after');
      final raw = selectionV3Base64(key['public_key'], 32, exact: 32);
      final id = key['key_id']! as String;
      requireV3(
        'sha256:${selectionV3Digest(raw)}' == id &&
            ed25519PublicKeyIsValid(raw) &&
            roleById[id] == role,
        'signer_role',
        'invalid Ed25519 role key or history',
      );
      requireV3(
        !revoked.contains(id),
        'signer_revoked',
        'revoked active role key',
      );
    }
  }
  _malformedUnless(total <= 32, 'total update role key limit');
}

void _encryption(SelectionV3Json value, {required bool native}) => requireV3(
  value['encryption'] ==
          (native ? 'transport-aes-256-gcm' : 'artifact-aes-256-gcm') &&
      (value['artifact_key_id'] == null) == native,
  'scope_mismatch',
  'artifact encryption',
);

void _mapping(SelectionV3Json value, {bool? native}) {
  final target = selectionV3Object(value['target']);
  if (target['kind'] == 'base') {
    requireV3(
      target['patch_number'] == null &&
          target['artifact_hash'] == null &&
          target['artifact_key_id'] == null &&
          target['encryption'] == 'none' &&
          value['license_type'] == 'free',
      'scope_mismatch',
      'invalid BASE mapping',
    );
  } else {
    _malformedUnless(
      target['patch_number'] != null && target['artifact_hash'] != null,
      'patch mapping number and hash required',
    );
    _encryption(target, native: native ?? target['artifact_key_id'] == null);
  }
}

void _descriptor(SelectionV3Json value) {
  final scope = selectionV3Object(value['scope']);
  _target(scope);
  if (scope['runtime_profile'] == 'ios-aot-link') {
    _mapping(value, native: true);
  }
}

void _online(SelectionV3Json value, SelectionV3Json descriptor) {
  final request = selectionV3Object(value['request']);
  _question(request);
  final scope = selectionV3Object(descriptor['scope']);
  if (request['runtime_profile'] != 'ios-aot-link' &&
      scope['runtime_profile'] != 'ios-aot-link') {
    return;
  }
  requireV3(
    scope.entries.every((entry) => request[entry.key] == entry.value),
    'scope_mismatch',
    'iOS AOT link descriptor scope',
  );
  final delivery = value['delivery'] as SelectionV3Json?;
  final target = selectionV3Object(descriptor['target']);
  requireV3(
    target['kind'] == 'base'
        ? delivery == null
        : delivery?['encryption'] != null,
    'scope_mismatch',
    'iOS AOT link delivery encryption',
  );
}

void _artifact(SelectionV3Json value) {
  final release = selectionV3Object(value['release']);
  _profile(release);
  _target(value);
  _nativeProfile(release, value);
  final native = selectionV3UsesTransportEncryption(value['runtime_profile']);
  _encryption(value, native: native);
  requireV3(
    value['format'] == selectionV3ArtifactFormat(value['runtime_profile']),
    'scope_mismatch',
    'artifact format',
  );
  validateSelectionV3Blob(
    selectionV3Object(value['transport']),
    selectionV3PatchBytes,
  );
  if (!native) {
    validateSelectionV3Blob(
      selectionV3Object(value['artifact']),
      selectionV3PatchBytes,
    );
  }
}

Set<Object?> _targetIds(Object? entries) {
  final objects = selectionV3Objects(entries);
  final ids = objects.map((entry) => entry['target_id']).toSet();
  _malformedUnless(
    ids.length == objects.length,
    'duplicate target association',
  );
  return ids;
}

/// Validates the frozen closed wrapper and publisher-side invariants.
SelectionV3Json validateSelectionV3Body(String kind, Object? input) {
  final shape = _shapes[kind];
  if (shape == null)
    throw ArgumentError('Unknown selection protocol 3 document');
  shape.check(input, r'$');
  final value = selectionV3Object(input);
  switch (kind) {
    case 'q':
      _question(value);
    case 'check-request':
      _question(selectionV3Object(value['request']));
    case 'challenge-request':
      _challenge(value, issued: false);
    case 'challenge':
      _challenge(value, issued: true);
    case 'challenge-response':
    case 'redemption-request':
      _challenge(selectionV3Object(value['challenge']), issued: true);
      if (kind == 'redemption-request')
        selectionV3Base64(value['proof'], 64, exact: 64);
    case 'key-response':
      selectionV3Base64(value['key'], 32, exact: 32);
    case 'prior':
      _prior(value);
    case 'assignment-request':
      _zeroPair(value['expected_epoch'], value['expected_grant_sha256']);
      _interval(value, 'not_before', 'offline_valid_until');
    case 'release':
      _profile(value);
    case 'target':
    case 'descriptor-scope':
      _target(value);
    case 'descriptor':
      _descriptor(value);
    case 'grant':
      _descriptor(selectionV3Object(value['descriptor']));
    case 'assignment-response':
    case 'online-selection':
      final grant = selectionV3Object(value['grant']);
      final descriptor = selectionV3Object(grant['descriptor']);
      _descriptor(descriptor);
      if (kind == 'online-selection') _online(value, descriptor);
    case 'update-delegation':
      _delegation(value);
    case 'patch-artifact':
      _artifact(value);
    case 'authority-put':
      _zeroPair(
        value['expected_generation'],
        value['expected_delegation_sha256'],
      );
      _targetIds(value['packages']);
      for (final entry in selectionV3Objects(value['packages'])) {
        selectionV3Base64(entry['compiled_yaml'], selectionV3YamlBytes);
      }
    case 'authority-editor-response':
      _targetIds(value['targets']);
    case 'artifact-create-response':
      selectionV3HttpsUrl(value['upload_url']! as String);
    case 'activation-request':
    case 'activation-response':
      final arches = value['arches']! as List<Object?>;
      _malformedUnless(
        _ordered(arches.cast<String>()) &&
            (value['status'] != 'active' || arches.isNotEmpty),
        'activation arch order or completeness',
      );
    case 'mapping-request':
      _mapping(value);
  }
  return value;
}

const _deviceBodies = {
  'authority-request',
  'check-request',
  'challenge-request',
  'challenge-response',
  'redemption-request',
  'enrollment-response',
  'key-response',
};

/// Reads one frozen v3 wrapper with its physical byte limit.
SelectionV3Json decodeSelectionV3Body(String kind, List<int> bytes) =>
    validateSelectionV3Body(
      kind,
      decodeSelectionV3Json(
        bytes,
        maximum: switch (kind) {
          'authority-put' => selectionV3AdmissionBytes,
          _ when _deviceBodies.contains(kind) => 8 * 1024,
          _ => selectionV3ControlBytes,
        },
      ),
    );

/// Computes the immutable target ID bound to [release] and [target].
String selectionV3TargetId(SelectionV3Json release, SelectionV3Json target) =>
    selectionV3JsonDigest({'release': release, 'target': target});

/// An opened certificate with its exact original signing bytes.
final class SelectionV3Signed {
  SelectionV3Signed._(this.kind, this.raw, this.payload, this.signatures);

  final String kind;
  final List<int> raw;
  final SelectionV3Json payload;
  final Map<String, List<int>> signatures;

  String get digest => selectionV3Digest(raw);
  List<int> get message => selectionV3SigningMessage(kind, digest);
}

/// The role-specific Ed25519 domain followed by the payload digest.
List<int> selectionV3SigningMessage(String kind, String digest) =>
    utf8.encode('open-shorebird.$kind-signature.v3:$digest');

/// Opens canonical bounded payload bytes and validates envelope shape.
SelectionV3Signed openSelectionV3Signed(String kind, Object? input) {
  final envelope = validateSelectionV3Body('$kind-envelope', input);
  final limit = kind == 'patch-artifact' ? 8 * 1024 : 32 * 1024;
  final raw = selectionV3Base64(envelope['payload'], limit);
  final payload = validateSelectionV3Body(
    kind,
    decodeSelectionV3Json(raw, maximum: limit, canonical: true),
  );
  final entries = selectionV3Objects(envelope['signatures']);
  final ids = entries.map((entry) => entry['key_id']! as String);
  _malformedUnless(_ordered(ids), 'signature key order or uniqueness');
  final signatures = <String, List<int>>{
    for (final entry in entries)
      entry['key_id']! as String: selectionV3Base64(
        entry['signature'],
        64,
        exact: 64,
      ),
  };
  requireV3(
    kind == 'update-delegation' ||
        signatures.keys.single == payload['signer_key_id'],
    'signer_role',
    'role envelope signer mismatch',
  );
  return SelectionV3Signed._(kind, raw, payload, signatures);
}
