import 'dart:convert';

import 'package:flutter_compile/src/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

import '../../../helpers/network_fakes.dart';
import '../../../helpers/recording_logger.dart';
import '../../../helpers/temp_home.dart';
import '../../../helpers/test_helpers.dart';

const _releasesRequest = 'GET /api/v1/releases?app_id=app-1';
const _onlyReads = 'The request may have reached the server. It only reads '
    'from the server, so nothing was changed there.';
const _ifItRepeats = 'If this keeps happening, check that the address is '
    'right, including http:// or https://, and your network connection. To '
    'use a different server, run "fcp codepush login --server <url>" or '
    '"fcp config set codepush_server <url>". The default is '
    'https://api.codepush.flutterplaza.com.';

Map<String, dynamic> _patch(int number) => {
      'id': 'patch-$number',
      'number': number,
      'is_active': true,
      'rollout_percentage': 100,
    };

/// `status` reads the releases with one request and then the patches of
/// each release with one request more. When a later request fails, the
/// releases are still shown — and a patch list that could not be read
/// must never look like an empty one.
///
/// The stand-in here lists three releases; what it does when asked for
/// the patches of the second is each test's own.
void main() {
  final tempHome = TempHome();
  late FlutterCompileCommandRunner commandRunner;
  late List<String> shown;
  late WireServer server;

  /// The stand-in's answer when asked for the patches of the second
  /// release; null hangs up on the request.
  late WireAnswer? Function() secondRelease;

  /// Called with each request before it is answered.
  late void Function(String request) onRequest;

  /// The versions of the releases the stand-in lists, oldest first.
  late List<String> versions;

  /// The stand-in's answer when asked for the patches of the first
  /// release; null hangs up on the request.
  late WireAnswer? Function() firstRelease;

  setUp(() async {
    tempHome.setUp();
    final fixture = createTestCommandRunner();
    commandRunner = fixture.commandRunner;
    shown = recordOutput(fixture.logger);

    onRequest = (_) {};
    versions = ['1.0.0+1', '1.0.1+2', '1.0.2+3'];
    firstRelease = () => WireAnswer.json(200, {
          'patches': [_patch(1), _patch(2)],
        });
    server = await WireServer.answering((request) {
      onRequest(request);
      if (request == _releasesRequest) {
        return WireAnswer.json(200, {
          'app_name': 'Demo',
          'releases': [
            for (final (n, version) in versions.indexed)
              {
                'id': 'release-${n + 1}',
                'version': version,
                'created_at': '2026-01-0${n + 1}',
              },
          ],
        });
      }
      return switch (request) {
        'GET /api/v1/patches?release_id=release-1' => firstRelease(),
        'GET /api/v1/patches?release_id=release-2' => secondRelease(),
        'GET /api/v1/patches?release_id=release-3' => WireAnswer.json(200, {
            'patches': [_patch(3)],
          }),
        _ => WireAnswer.json(500, {'error': 'unexpected request: $request'}),
      };
    });
    await CodePushClient.storeToken('saved-login-marker');
    await CodePushClient.storeServerUrl(server.address);
  });

  tearDown(() async {
    await server.close();
    tempHome.tearDown();
  });

  Future<int?> status({bool asJson = false}) => commandRunner.run([
        'codepush',
        'status',
        '--app-id',
        'app-1',
        if (asJson) '--json',
      ]);

  /// The one line `--json` printed, decoded.
  Map<String, dynamic> payload() {
    expect(shown.last, startsWith('info: {'));
    expect(shown.last, isNot(contains('\n')));
    return json.decode(shown.last.substring('info: '.length))
        as Map<String, dynamic>;
  }

  List<Object?> patchCounts(Map<String, dynamic> payload) => [
        for (final release in payload['releases'] as List<dynamic>)
          (release as Map<String, dynamic>)['patch_count'],
      ];

  Matcher lostLine() => matches(
        RegExp(
          '^The connection to the code push server at '
          '${RegExp.escape(server.address)} was lost before its answer '
          r'arrived( \([^()]+\))?\.$',
        ),
      );

  void expectNothingLeaked() {
    final everything = shown.join('\n');
    expect(everything.toLowerCase(), isNot(contains('try again')));
    expect(everything, isNot(contains('Exception')));
    expect(everything, isNot(contains('saved-login-marker')));
  }

  group('the connection is lost while the patches are read:', () {
    setUp(() => secondRelease = () => null);

    test(
        '--json keeps the releases, marks the counts it does not know, '
        'and says why', () async {
      final exitCode = await status(asJson: true);

      // The same exit code as when the first request fails: the
      // answer is the JSON, and its `error` field.
      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      final result = payload();
      expect(result['configured'], isTrue);
      expect(result['logged_in'], isTrue);
      expect(result['app_id'], 'app-1');
      expect(result['app_name'], 'Demo');
      // Not 0: the second was asked for and never answered, the third
      // was not asked for at all.
      expect(patchCounts(result), [2, null, null]);
      expect(result.containsKey('total_patches'), isTrue);
      expect(result['total_patches'], isNull);

      const lead = 'The patches of 2 of 3 releases could not be read, so '
          'the patch counts are incomplete. ';
      final error = result['error'] as String;
      expect(error, startsWith(lead));
      expect(error, endsWith('. $_onlyReads $_ifItRepeats'));
      expect(
        error.substring(
          lead.length,
          error.length - ' $_onlyReads $_ifItRepeats'.length,
        ),
        lostLine(),
      );
      // Nothing more was asked once the connection had gone.
      expect(server.requests, [
        _releasesRequest,
        'GET /api/v1/patches?release_id=release-1',
        'GET /api/v1/patches?release_id=release-2',
      ]);
      expectNothingLeaked();
    });

    test('the list shows every release, then says what is missing and why',
        () async {
      final exitCode = await status();

      // The same exit code as when the first request fails.
      expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
      expect(shown, contains('complete: Status for app app-1'));
      expect(
        shown.where((line) => line.startsWith('info:   Release ')),
        [
          'info:   Release 1.0.0+1',
          'info:   Release 1.0.1+2',
          'info:   Release 1.0.2+3',
        ],
      );
      expect(
        shown,
        contains('info:       #2 — active, 100% rollout (patch-2)'),
      );
      expect(
        shown.where((line) => line == 'info:     Patches: could not be read'),
        hasLength(2),
      );
      expect(shown, isNot(contains('info:     Patches: none')));

      // Said last, and once: the spinner had already ended well.
      expect(shown.where((line) => line.startsWith('fail: ')), isEmpty);
      expect(shown.where((line) => line.startsWith('err: ')), hasLength(1));
      final lines = shown.last.split('\n');
      expect(lines, hasLength(4), reason: shown.last);
      expect(
        lines[0],
        'err: The patches of 2 of 3 releases could not be read, so the list '
        'above is incomplete.',
      );
      expect(lines[1], lostLine());
      expect(lines[2], _onlyReads);
      expect(lines[3], _ifItRepeats);
      expectNothingLeaked();
    });
  });

  test(
      'the server stops listening while the patches are read: --json says '
      'it could not be reached', () async {
    // Never reached: the server stops listening while it answers for
    // the first release, so the next connection is refused.
    secondRelease = () => null;
    onRequest = (request) {
      if (request.endsWith('release_id=release-1')) server.close();
    };

    final exitCode = await status(asJson: true);

    expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
    final result = payload();
    expect(patchCounts(result), [2, null, null]);
    expect(result['total_patches'], isNull);
    expect(
      result['error'],
      'The patches of 2 of 3 releases could not be read, so the patch '
      'counts are incomplete. Could not reach the code push server at '
      '${server.address}: the connection was refused. Check that the '
      'server is running and that the address is right. To use a different '
      'server, run "fcp codepush login --server <url>" or "fcp config set '
      'codepush_server <url>". The default is '
      'https://api.codepush.flutterplaza.com.',
    );
    // The second release was asked for and no connection opened.
    expect(server.requests, hasLength(2));
    expectNothingLeaked();
  });

  group('the server answers with an error for one release:', () {
    setUp(() {
      secondRelease =
          () => WireAnswer.json(503, {'error': 'Service unavailable'});
    });

    const why = 'The server answered with an error for release release-2: '
        'Service unavailable.';

    test('--json marks the count it does not know, says why, and goes on',
        () async {
      final exitCode = await status(asJson: true);

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      final result = payload();
      expect(result['configured'], isTrue);
      expect(result['logged_in'], isTrue);
      // The server is there: the release after the refused one is read.
      expect(patchCounts(result), [2, null, 1]);
      expect(result['total_patches'], isNull);
      expect(
        result['error'],
        'The patches of 1 of 3 releases could not be read, so the patch '
        'counts are incomplete. $why',
      );
      expect(server.requests, hasLength(4));
    });

    test('the list says so, and the command fails', () async {
      final exitCode = await status();

      expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
      expect(
        shown.where((line) => line.startsWith('info:   Release ')),
        hasLength(3),
      );
      expect(
        shown.where((line) => line == 'info:     Patches: could not be read'),
        hasLength(1),
      );
      expect(shown, isNot(contains('info:     Patches: none')));
      expect(
        shown,
        contains('info:       #3 — active, 100% rollout (patch-3)'),
      );
      expect(
        shown.last,
        'err: The patches of 1 of 3 releases could not be read, so the list '
        'above is incomplete.\n$why',
      );
    });
  });

  test('an answer that is not text is not taken for "no patches"', () async {
    // Not UTF-8.
    secondRelease = () => WireAnswer.bytes(200, [0xff, 0xfe, 0xfd]);

    final exitCode = await status(asJson: true);

    expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
    final result = payload();
    expect(patchCounts(result), [2, null, 1]);
    expect(result['total_patches'], isNull);
    expect(
      result['error'],
      startsWith(
        'The patches of 1 of 3 releases could not be read, so the patch '
        'counts are incomplete. The answer for release release-2 could not '
        'be read: ',
      ),
    );
    expect(server.requests, hasLength(4));
  });

  test(
      'an error for one release, then a lost connection: the first reason '
      'is the one given, and nothing more is asked', () async {
    firstRelease = () => WireAnswer.json(500, {'error': 'Internal error'});
    secondRelease = () => null;

    final exitCode = await status(asJson: true);

    expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
    final result = payload();
    expect(patchCounts(result), [null, null, null]);
    expect(result['total_patches'], isNull);
    expect(
      result['error'],
      'The patches of 3 of 3 releases could not be read, so the patch '
      'counts are incomplete. The server answered with an error for '
      'release release-1: Internal error.',
    );
    // The third release was not asked for: the connection had gone.
    expect(server.requests, hasLength(3));
  });

  test('one release whose patches cannot be read: nothing is counted',
      () async {
    versions = ['1.0.0+1'];
    firstRelease = () => null;

    expect(await status(), ExitCode.software.code, reason: shown.join('\n'));
    expect(shown, contains('info:     Patches: could not be read'));
    expect(
      shown.last.split('\n').first,
      'err: The patches of 1 of 1 release could not be read, so the list '
      'above is incomplete.',
    );

    shown.clear();
    expect(await status(asJson: true), ExitCode.success.code);
    final result = payload();
    expect(patchCounts(result), [null]);
    expect(result['total_patches'], isNull);
    expect(
      result['error'],
      startsWith(
        'The patches of 1 of 1 release could not be read, so the patch '
        'counts are incomplete. ',
      ),
    );
  });

  group('nothing is missing:', () {
    test('an answer without a patch list reads as no patches, as before',
        () async {
      secondRelease = () => WireAnswer.json(200, {'ok': true});

      final exitCode = await status(asJson: true);

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      final result = payload();
      expect(patchCounts(result), [2, 0, 1]);
      expect(result['total_patches'], 3);
      expect(result.containsKey('error'), isFalse);
    });

    test('a release with no patches counts as 0', () async {
      secondRelease = () => WireAnswer.json(200, {'patches': <Object>[]});

      final exitCode = await status(asJson: true);

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      final result = payload();
      expect(patchCounts(result), [2, 0, 1]);
      expect(result['total_patches'], 3);
      expect(result.containsKey('error'), isFalse);
      expect(server.requests, hasLength(4));
    });

    test('a release that is gone by the time it is asked for counts as 0',
        () async {
      secondRelease = () => WireAnswer.json(404, {'error': 'Not found'});

      final exitCode = await status(asJson: true);

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      final result = payload();
      expect(patchCounts(result), [2, 0, 1]);
      expect(result['total_patches'], 3);
      expect(result.containsKey('error'), isFalse);
    });

    test('the list shows "none" for the release without patches', () async {
      secondRelease = () => WireAnswer.json(200, {'patches': <Object>[]});

      final exitCode = await status();

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      expect(
        shown.where((line) => line == 'info:     Patches: none'),
        hasLength(1),
      );
      expect(shown, isNot(contains('info:     Patches: could not be read')));
      expect(shown.where((line) => line.startsWith('err: ')), isEmpty);
      expect(
        shown,
        contains('info:       #3 — active, 100% rollout (patch-3)'),
      );
    });
  });
}
