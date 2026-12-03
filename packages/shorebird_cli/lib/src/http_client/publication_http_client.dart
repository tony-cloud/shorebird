import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shorebird_cli/src/platform.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';

/// An extra CA file for configured first-party publication and authentication.
const publicationCaEnvironmentVariable = 'SHOREBIRD_PUBLICATION_CA_FILE';

/// Creates a private transport. An operator's CA can authenticate only exact
/// HTTPS origins configured for CodePush or its auth service. Storage URLs on
/// other origins and dependency origins use normal platform trust.
http.Client publicationHttpClient({bool autoUncompress = true}) {
  IOClient client([SecurityContext? context]) => IOClient(
    HttpClient(context: context)
      ..connectionTimeout = const Duration(seconds: 10)
      ..autoUncompress = autoUncompress,
  );

  final public = client();
  final caPath = platform.environment[publicationCaEnvironmentVariable];
  if (caPath == null) return public;
  final origins = {
    for (final uri in [shorebirdEnv.hostedUri, shorebirdEnv.authServiceUri])
      if (uri != null && uri.scheme == 'https' && uri.hasAuthority) uri.origin,
  };
  return PublicationCaClient(
    origins: origins,
    publicClient: public,
    firstPartyClient: () {
      final context = SecurityContext(withTrustedRoots: true);
      try {
        context.setTrustedCertificates(caPath);
      } on Exception {
        throw http.ClientException(
          'Could not load $publicationCaEnvironmentVariable. Supply a trusted CA PEM file.',
        );
      }
      return client(context);
    },
  );
}

/// Routes only the declared first-party origins through the private trust
/// context. Each client is owned and closed by this transport.
final class PublicationCaClient extends http.BaseClient {
  PublicationCaClient({
    required Set<String> origins,
    required http.Client publicClient,
    required http.Client Function() firstPartyClient,
  }) : _origins = Set.unmodifiable(origins),
       _public = publicClient,
       _createPrivate = firstPartyClient;

  final Set<String> _origins;
  final http.Client _public;
  final http.Client Function() _createPrivate;
  http.Client? _private;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final uri = request.url;
    if (uri.scheme != 'https' ||
        !uri.hasAuthority ||
        uri.authority.contains('@') ||
        !_origins.contains(uri.origin)) {
      return _public.send(request);
    }
    request.followRedirects = false;
    return (_private ??= _createPrivate()).send(request);
  }

  @override
  void close() {
    _private?.close();
    _public.close();
    super.close();
  }
}
