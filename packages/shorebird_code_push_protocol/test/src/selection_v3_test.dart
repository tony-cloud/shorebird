import 'dart:io';

import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

const _manifestDigest =
    'c39ef6b5aee44ceca6c3ca1ad1c7bf9108466fe26390ba9a2608c71030c850ed';
final _corpus = Directory('test/fixtures/selection-v3');

List<int> _read(String name) => File('${_corpus.path}/$name').readAsBytesSync();

Object? _document(Object? name) =>
    name == null ? null : decodeSelectionV3Json(_read(name as String));

SelectionV3Json _map(Object? value) => selectionV3Object(value);

SelectionV3Authority _authority(
  SelectionV3Json args, {
  bool current = false,
  Iterable<SelectionV3Trust> observed = const [],
  SelectionV3Authority? previous,
}) => verifySelectionV3Authority(
  trust: _document(args['trust']),
  delegation: _document(args['delegation']),
  pin: _read(args['pin']! as String),
  now: args['now']! as int,
  production: args['production'] as bool? ?? false,
  live: current,
  previous: previous,
  observed: observed,
  expectedRelease: args['expected_release'] == null
      ? null
      : _map(_document(args['expected_release'])),
);

void main() {
  for (final request in [true, false]) {
    final kind = request ? 'activation-request' : 'activation-response';
    test('$kind accepts only a bounded optional list of patch groups', () {
      final prefix = request ? 'expected_' : '';
      final fields = {
        'version': 3,
        'request_id': '22222222-2222-4222-8222-222222222222',
        '${prefix}generation': '2',
        '${prefix}delegation_sha256': 'a' * 64,
        'platform': 'linux',
        'status': 'active',
        'arches': ['aarch64'],
      };
      validateSelectionV3Body(kind, fields);
      validateSelectionV3Body(kind, {
        ...fields,
        'patch_groups': ['beta'],
      });
      for (final invalid in [
        null,
        <String>[],
        [''],
        [42],
        List.filled(11, 'beta'),
      ]) {
        expect(
          () => validateSelectionV3Body(kind, {
            ...fields,
            'patch_groups': invalid,
          }),
          throwsFormatException,
        );
      }
      expect(
        () => validateSelectionV3Body(kind, {...fields, 'unknown': true}),
        throwsFormatException,
      );
      expect(
        () => validateSelectionV3Body(
          kind,
          {
            ...fields,
            'patch_groups': ['beta'],
          }..remove('platform'),
        ),
        throwsFormatException,
      );
    });
  }

  final manifest = _map(_document('manifest.json'));
  test('the frozen protocol 3 corpus bytes match the workspace manifest', () {
    expect(selectionV3Digest(_read('manifest.json')), _manifestDigest);
    expect(
      selectionV3DevelopmentRootIds,
      (manifest['development_root_key_ids']! as List<Object?>).toSet(),
    );
    for (final MapEntry(:key, :value) in _map(manifest['files']).entries) {
      final bytes = _read(key);
      final fingerprint = _map(value);
      expect('${bytes.length}', fingerprint['size'], reason: key);
      expect(selectionV3Digest(bytes), fingerprint['sha256'], reason: key);
    }
    expect(
      _corpus.listSync(recursive: true).whereType<File>().length,
      _map(manifest['files']).length + 1,
    );
  });

  group('iOS AOT link', () {
    final scopeMismatch = throwsA(
      isA<SelectionV3Exception>().having(
        (e) => e.code,
        'code',
        'scope_mismatch',
      ),
    );

    test('binds the diff base, whole VMCode file and plaintext delta', () {
      final target = validateSelectionV3Body(
        'target',
        _document('package/target-ios-aot-link.json'),
      );
      final statement = openSelectionV3Signed(
        'patch-artifact',
        _document('certificates/artifact-ios-aot-link.json'),
      ).payload;
      expect(target['runtime_profile'], 'ios-aot-link');
      expect(target['supplement'], isNotNull);
      expect(
        target['base_artifact_hash'],
        selectionV3Digest(_read('content/ios-aot-link-base.bin')),
      );
      expect(statement['base_artifact_hash'], target['base_artifact_hash']);
      expect(statement['format'], 'ios-aot-link-vmcode-v1');
      expect(statement['encryption'], 'transport-aes-256-gcm');
      expect(statement['artifact_key_id'], isNull);
      for (final (key, suffix) in [
        ('artifact', 'artifact.bin'),
        ('transport', 'transport.zst'),
      ]) {
        final bytes = _read('content/ios-aot-link-$suffix');
        expect(statement[key], {
          'size': '${bytes.length}',
          'sha256': selectionV3Digest(bytes),
        });
      }
    });

    test('rejects missing supplements and non-device targets', () {
      final target = _map(_document('package/target-ios-aot-link.json'));
      for (final change in [
        {'supplement': null},
        {'platform': 'android'},
        {'arch': 'x86_64'},
        {'host_abi_hash': 'aa' * 32},
      ]) {
        expect(
          () => validateSelectionV3Body('target', {...target, ...change}),
          scopeMismatch,
        );
      }
    });

    test('rejects incompatible runtime, format, encryption and sizes', () {
      final statement = openSelectionV3Signed(
        'patch-artifact',
        _document('certificates/artifact-ios-aot-link.json'),
      ).payload;
      for (final change in [
        {'runtime_profile': 'native-aot'},
        {'format': 'native-aot-image-v1'},
        {'format': 'open-aot-vmcode-encrypted-v1'},
        {'encryption': 'artifact-aes-256-gcm', 'artifact_key_id': 'key'},
        {'artifact_key_id': 'key'},
        {
          'release': {
            ..._map(statement['release']),
            'security_profile': 'hardened-diversified',
            'diversification_profile_id': 'sha256:${'11' * 32}',
          },
        },
      ]) {
        expect(
          () => validateSelectionV3Body('patch-artifact', {
            ...statement,
            ...change,
          }),
          scopeMismatch,
        );
      }
      expect(
        () => validateSelectionV3Body('patch-artifact', {
          ...statement,
          'transport': {
            ..._map(statement['transport']),
            'size': '${selectionV3PatchBytes + 1}',
          },
        }),
        throwsFormatException,
      );
    });

    test('enforces the profile in checks and signed descriptors', () {
      final online = openSelectionV3Signed(
        'online-selection',
        _document('certificates/selection-ios-aot-link.json'),
      ).payload;
      final question = _map(online['request']);
      final descriptor = _map(_map(online['grant'])['descriptor']);
      expect(question['runtime_profile'], 'ios-aot-link');
      expect(_map(descriptor['scope'])['runtime_profile'], 'ios-aot-link');
      expect(
        () => validateSelectionV3Body('check-request', {
          'selection_protocol': 3,
          'request': {...question, 'arch': 'arm'},
        }),
        scopeMismatch,
      );
      expect(
        () => validateSelectionV3Body('online-selection', {
          ...online,
          'delivery': {..._map(online['delivery']), 'encryption': null},
        }),
        scopeMismatch,
      );
      expect(
        () => validateSelectionV3Body('online-selection', {
          ...online,
          'request': {...question, 'runtime_profile': 'native-aot'},
        }),
        scopeMismatch,
      );
      expect(
        () => validateSelectionV3Body('descriptor', {
          ...descriptor,
          'target': {
            ..._map(descriptor['target']),
            'encryption': 'artifact-aes-256-gcm',
            'artifact_key_id': 'key',
          },
        }),
        scopeMismatch,
      );
    });
  });

  for (final vector in selectionV3Objects(manifest['cases'])) {
    final args = _map(vector['inputs']);
    final operation = vector['operation']! as String;
    if (!const {
      'body',
      'authority',
      'statement',
      'editor-authority',
      'statement-identity',
    }.contains(operation))
      continue;
    test(vector['id']! as String, () {
      void run() {
        switch (operation) {
          case 'body':
            decodeSelectionV3Body(
              args['kind']! as String,
              _read(args['body']! as String),
            );
          case 'authority':
            final previous = args['previous'] == null
                ? null
                : _authority({
                    ...args,
                    ..._map(args['previous']),
                    'production': false,
                  });
            final pin = _read(args['pin']! as String);
            _authority(
              args,
              current: args['live'] as bool? ?? false,
              previous: previous,
              observed: [
                for (final file in (args['observed']! as List<Object?>))
                  verifySelectionV3Trust(
                    _document(file),
                    pin,
                    production: false,
                  ),
              ],
            );
          case 'statement':
            verifySelectionV3Statement(
              _document(args['statement']),
              _authority(args),
              args['now']! as int,
              nativeLimit:
                  args['native_limit'] as int? ?? selectionV3NativeBytes,
            );
          case 'editor-authority':
            final response = decodeSelectionV3Body(
              'authority-editor-response',
              _read(args['response']! as String),
            );
            final authority = verifySelectionV3Authority(
              trust: response['trust'],
              delegation: response['delegation'],
              pin: _read(args['pin']! as String),
              now: args['now']! as int,
              production: false,
              live: false,
            );
            verifySelectionV3Associations(authority, response['targets']);
          case 'statement-identity':
            final old = openSelectionV3Signed(
              'patch-artifact',
              _document(args['stored']),
            );
            final retry = openSelectionV3Signed(
              'patch-artifact',
              _document(args['incoming']),
            );
            requireV3(
              old.digest == retry.digest,
              'artifact_unapproved',
              'immutable statement changed',
            );
        }
      }

      if (vector['expected'] == 'accept') {
        expect(run, returnsNormally);
      } else {
        expect(
          run,
          throwsA(
            isA<SelectionV3Exception>().having(
              (e) => e.code,
              'code',
              vector['expected'],
            ),
          ),
        );
      }
    });
  }
}
