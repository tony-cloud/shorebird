/// Helpers for redacting secrets, tokens, cookies, and sensitive URL parts
/// from error messages and diagnostic logs.
library;

const _redacted = '<redacted>';

/// Matches Shorebird API keys and OAuth tokens (`sb_api_...`, `sb_at_...`,
/// `sb_rt_...`).
final _shorebirdTokenPattern = RegExp(
  r'\bsb_(?:api|at|rt)_[A-Za-z0-9._~+/=-]+',
);

/// Matches `Authorization` schemes (`Bearer <token>`, `Basic <token>`).
final _authSchemePattern = RegExp(
  r'\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+',
  caseSensitive: false,
);

/// Matches compact JWS/JWT tokens (`header.payload.signature`).
final _jwtPattern = RegExp(
  r'\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b',
);

/// Matches `Cookie:` / `Set-Cookie:` header lines.
final _cookieHeaderPattern = RegExp(
  r'\b(Set-Cookie|Cookie)\s*:\s*[^\r\n]+',
  caseSensitive: false,
);

/// Matches JSON string fields carrying secrets, tokens, or cookies.
final _jsonSecretPattern = RegExp(
  '"(access_token|refresh_token|id_token|device_code|client_secret|'
  'authorization|cookie|set-cookie|token|password|secret|sig|signature|'
  r'session|session_id)"\s*:\s*"[^"]*"',
  caseSensitive: false,
);

/// Matches `key=value` pairs for sensitive parameters (form bodies, cookies,
/// query fragments).
final _keyValueSecretPattern = RegExp(
  r'\b(access_token|refresh_token|id_token|device_code|client_secret|'
  'client_assertion|subject_token|token|password|secret|sig|signature|'
  'session|session_id|x-goog-signature|x-amz-signature|'
  r'x-amz-security-token|code_verifier|code)=([^\s&;,"\x27]+)',
  caseSensitive: false,
);

/// Matches HTTP(S) URLs so credentials, query strings, and fragments can be
/// stripped before logging.
final _urlPattern = RegExp(r'''https?://[^\s"'<>()]+''', caseSensitive: false);

/// Returns [uri] with userinfo, query parameters, and fragments removed so
/// credentials and signed query tokens are never written to logs.
String sanitizeUrlForLogging(Uri uri) {
  if (uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment) {
    return uri.toString();
  }
  final clean = Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
  );
  return uri.hasQuery ? '$clean?$_redacted' : clean.toString();
}

/// Redacts tokens, cookies, credentials, and sensitive URL parts from [input].
String redactSensitiveText(String input) {
  if (input.isEmpty) return input;
  var result = input;
  result = result.replaceAllMapped(_urlPattern, (match) {
    final raw = match.group(0)!;
    // Preserve trailing punctuation such as "." or ")" outside the URL.
    final trimmed = raw.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
    final suffix = raw.substring(trimmed.length);
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null || !parsed.hasAuthority) return _redacted;
    if (parsed.userInfo.isEmpty && !parsed.hasQuery && !parsed.hasFragment) {
      return raw;
    }
    return '${sanitizeUrlForLogging(parsed)}$suffix';
  });
  result = result.replaceAllMapped(
    _cookieHeaderPattern,
    (match) => '${match.group(1)}: $_redacted',
  );
  result = result.replaceAllMapped(
    _jsonSecretPattern,
    (match) => '"${match.group(1)}":"$_redacted"',
  );
  result = result.replaceAllMapped(
    _authSchemePattern,
    (match) => '${match.group(1)} $_redacted',
  );
  result = result.replaceAll(_shorebirdTokenPattern, _redacted);
  result = result.replaceAll(_jwtPattern, _redacted);
  result = result.replaceAllMapped(
    _keyValueSecretPattern,
    (match) => '${match.group(1)}=<redacted>',
  );
  return result;
}
