import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shorebird_cli/src/selection_v3/publication_journal.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';
import 'package:test/test.dart';

import '../helpers.dart';

void main() {
  useTempWorkingDirectory();
  late Directory temporary;
  late Directory directory;
  const binding = <String, Object?>{
    'targets': ['aarch64', 'x86_64'],
  };
  final base = Uri.parse('https://publication.example/api/v1');
  V3PublicationJournal open([SelectionV3Json operation = binding]) =>
      V3PublicationJournal.open(directory, operation, apiBase: base);

  setUp(() {
    temporary = Directory.systemTemp.createTempSync();
    directory = Directory(p.join(temporary.path, 'patch'));
  });
  tearDown(() => temporary.deleteSync(recursive: true));

  test('recovers lost and acknowledged replies for independent target CAS', () {
    const arm = {'request_id': 'arm-id', 'expected_mapping_revision': '3'};
    const x64 = {'request_id': 'x64-id', 'expected_mapping_revision': '9'};
    final first = open();
    first
      ..request('reserve', () => {'request_id': 'reserve-id'})
      ..record('receipt:reserve', {'patch_number': '7'})
      ..request('map:aarch64', () => arm)
      ..record('receipt:map:aarch64', {'mapping_revision': '4'})
      ..request('map:x86_64', () => x64)
      ..close();

    final retry = open();
    try {
      Never generate() => throw StateError('would generate a new request');
      expect(retry.request('reserve', generate), {'request_id': 'reserve-id'});
      expect(retry.read('receipt:reserve'), {'patch_number': '7'});
      expect(retry.request('map:aarch64', generate), arm);
      expect(retry.read('receipt:map:aarch64'), {'mapping_revision': '4'});
      expect(retry.request('map:x86_64', generate), x64);
      expect(retry.read('receipt:map:x86_64'), isNull);
      expect(
        () => retry.record('receipt:map:aarch64', {'mapping_revision': '5'}),
        throwsA(isA<SelectionV3Exception>()),
      );
    } finally {
      retry.close();
    }
  });

  test('replays only the pending mutation with an identical body', () async {
    final submitted = <String, SelectionV3Json>{};
    final counts = <String, int>{};
    var loseReply = true;
    Future<void> map(
      V3PublicationJournal journal,
      String arch,
      String expected,
    ) async {
      final key = 'map:$arch';
      final body = journal.request(
        key,
        () => {
          'request_id': 'first-$arch',
          'expected_mapping_revision': expected,
        },
      );
      final receipt = {
        'request_id': body['request_id'],
        'mapping_revision': '${int.parse(expected) + 1}',
      };
      await journal.complete(
        key,
        send: () async {
          counts.update(arch, (count) => count + 1, ifAbsent: () => 1);
          expect(submitted.putIfAbsent(arch, () => body), body);
          if (arch == 'x86_64' && loseReply) {
            loseReply = false;
            throw StateError('lost reply after commit');
          }
          return receipt;
        },
        verify: (actual) => expect(actual, receipt),
      );
    }

    final first = open();
    try {
      await map(first, 'aarch64', '3');
      await expectLater(map(first, 'x86_64', '9'), throwsStateError);
    } finally {
      first.close();
    }

    final retry = open();
    try {
      await map(retry, 'aarch64', '3');
      await map(retry, 'x86_64', '9');
      expect(counts, {'aarch64': 1, 'x86_64': 2});
    } finally {
      retry.close();
    }
  });

  for (final operation in ['patch', 'activate']) {
    test('$operation retry is bound to the full API path of its server', () {
      final scope = {...binding, 'operation': operation};
      Uri apiBase(String prefix) {
        final client = CodePushClient(
          hostedUri: Uri.parse('https://publication.example/$prefix'),
        );
        try {
          return client.apiBaseUri;
        } finally {
          client.close();
        }
      }

      final first = V3PublicationJournal.open(
        directory,
        scope,
        apiBase: apiBase('first/'),
      );
      first
        ..record('receipt', {'request_id': 'committed'})
        ..close();
      expect(
        () => V3PublicationJournal.open(
          directory,
          scope,
          apiBase: apiBase('second/'),
        ),
        throwsA(isA<SelectionV3Exception>()),
      );
      final retry = V3PublicationJournal.open(
        directory,
        scope,
        apiBase: apiBase('first'),
      );
      try {
        expect(retry.read('receipt'), {'request_id': 'committed'});
      } finally {
        retry.close();
      }
    });
  }

  test('refuses an old origin-only journal without a deployment binding', () {
    V3PublicationJournal.open(directory, binding, apiBase: base).close();
    File(p.join(directory.path, 'publication.json')).writeAsStringSync(
      encodeSelectionV3Json({
        'binding': {...binding, 'origin': base.origin},
        'receipt': {'request_id': 'committed'},
      }),
    );
    expect(open, throwsA(isA<SelectionV3Exception>()));
  });

  test('refuses to resume with a different scope or a linked journal', () {
    open().close();
    expect(
      () => open({...binding, 'authority': 'rotated'}),
      throwsA(isA<SelectionV3Exception>()),
    );
    if (Platform.isWindows) return;
    final original = File(p.join(directory.path, 'publication.json'));
    final moved = original.renameSync(p.join(temporary.path, 'moved'));
    Link(original.path).createSync(moved.path);
    expect(
      () => open(),
      throwsA(isA<SelectionV3Exception>()),
    );
  });
}
