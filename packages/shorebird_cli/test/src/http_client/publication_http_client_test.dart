import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shorebird_cli/src/http_client/publication_http_client.dart';
import 'package:test/test.dart';

import '../helpers.dart';

void main() {
  useTempWorkingDirectory();
  test(
    'private CA transport is confined to exact first-party HTTPS origins',
    () async {
      var privateCreations = 0;
      final private = MockClient((request) async {
        expect(request.followRedirects, isFalse);
        return http.Response('private', 200);
      });
      final public = MockClient((_) async => http.Response('public', 200));
      final client = PublicationCaClient(
        origins: {'https://updates.example:9443', 'https://auth.example'},
        publicClient: public,
        firstPartyClient: () {
          privateCreations++;
          return private;
        },
      );
      addTearDown(client.close);
      for (final url in [
        'https://updates.example/api/v1',
        'https://storage.example/upload?signature=test',
        'https://pub.dev/api/packages',
        'https://updates.example.invalid:9443',
        'http://updates.example:9443',
      ]) {
        expect((await client.get(Uri.parse(url))).body, 'public');
      }
      expect(privateCreations, 0);
      for (final url in [
        'https://updates.example:9443/api/v1',
        'https://updates.example:9443/storage/upload?signature=test',
        'https://auth.example/token',
      ]) {
        expect((await client.get(Uri.parse(url))).body, 'private');
      }
      expect(privateCreations, 1);
    },
  );
}
