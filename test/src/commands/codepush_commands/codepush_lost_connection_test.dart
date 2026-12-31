import 'dart:convert';
import 'dart:io';

import 'package:flutter_compile/src/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/functions.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

import '../../../helpers/codepush_commands.dart';
import '../../../helpers/network_fakes.dart';
import '../../../helpers/recording_logger.dart';
import '../../../helpers/temp_home.dart';
import '../../../helpers/test_helpers.dart';

const _arrived = 'The request may have reached the server';
const _onlyReads =
    '$_arrived. It only reads from the server, so nothing was changed there.';

/// For each command: the request it sends, and what it says when that
/// request went out and no answer came back.
const _whenLost = <String, (String, String)>{
  'account': ('GET /api/v1/account', _onlyReads),
  'status': ('GET /api/v1/releases?app_id=app-1', _onlyReads),
  'apps list': ('GET /api/v1/apps', _onlyReads),
  'billing usage': ('GET /api/v1/billing/usage', _onlyReads),
  'apps create': (
    'POST /api/v1/apps',
    '$_arrived: the app may have been created. Run "fcp codepush apps '
        'list" to see whether it is there before you run this command '
        'again.',
  ),
  'init': (
    'POST /api/v1/apps',
    '$_arrived: the app may have been created. Run "fcp codepush apps '
        'list" to see whether it is there. If it is, run "fcp codepush init '
        '--app-id <id>" in this project: running "fcp codepush init" again '
        'would create a second app.',
  ),
  'release': (
    'POST /api/v1/releases?app_id=app-1&',
    '$_arrived: the release may have been created. Run "fcp codepush '
        'status --app-id app-1" to see the app\'s releases before you run '
        'this command again: a second run would create a second release.',
  ),
  'patch': (
    'POST /api/v1/patches?release_id=release-1&',
    '$_arrived: the patch may have been created. Run "fcp codepush status '
        '--app-id <your app id>" to see the patches of release release-1 '
        'before you run this command again.',
  ),
  'rollback': (
    'POST /api/v1/patches/rollback',
    '$_arrived: the patch may have been deactivated. Run "fcp codepush '
        'status --app-id <your app id>" to see whether patch patch-1 is '
        'still active before you run this command again.',
  ),
  'keys register': (
    'PATCH /api/v1/apps',
    '$_arrived. The key may already be registered, and registering the '
        'same key again changes nothing.',
  ),
};

/// The commands whose request changes something that another command
/// can show: their message names that command. `keys register` changes
/// something too, but no command shows a registered key, so its message
/// says instead that registering the same key twice changes nothing.
const _checkable = ['apps create', 'init', 'release', 'patch', 'rollback'];

/// A request that reached the server and a request that never left are
/// different failures, and only one of them may be answered with "try
/// again": a second `release` creates a second release.
///
/// The server here is a loopback stand-in that reads each request to its
/// end and then hangs up, so the failure is the one a developer gets
/// when a proxy cuts the connection or the network drops.
void main() {
  final tempHome = TempHome();
  late FlutterCompileCommandRunner commandRunner;
  late List<String> shown;
  late Directory scratch;
  late WireServer server;

  setUp(() async {
    tempHome.setUp();
    final fixture = createTestCommandRunner();
    commandRunner = fixture.commandRunner;
    shown = recordOutput(fixture.logger);

    server = await WireServer.hangingUp();
    await CodePushClient.storeToken('saved-login-marker');
    await CodePushClient.storeServerUrl(server.address);

    scratch = Directory.systemTemp.createTempSync('lost_');
  });

  tearDown(() async {
    await server.close();
    scratch.deleteSync(recursive: true);
    tempHome.tearDown();
  });

  /// The first line: which server, and that the connection went after
  /// the request. The platform's own description of how it went sits in
  /// brackets and differs between platforms.
  Matcher lostLine({String prefix = ''}) => matches(
        RegExp(
          '^${RegExp.escape(prefix)}The connection to the code push server '
          'at ${RegExp.escape(server.address)} was lost before its answer '
          r'arrived( \([^()]+\))?\.$',
        ),
      );

  const ifItRepeats = 'If this keeps happening, check that the address is '
      'right, including http:// or https://, and your network connection. '
      'To use a different server, run "fcp codepush login --server <url>" '
      'or "fcp config set codepush_server <url>". The default is '
      'https://api.codepush.flutterplaza.com.';

  /// Never the advice that fits a request that was not sent, no
  /// exception dump, and never the saved login.
  void expectNoRetryAdviceAndNothingLeaked() {
    final everything = shown.join('\n');
    expect(everything.toLowerCase(), isNot(contains('try again')));
    expect(everything, isNot(contains('Could not reach')));
    expect(everything, isNot(contains('Exception')));
    expect(everything, isNot(contains('errno')));
    expect(everything, isNot(contains('saved-login-marker')));
  }

  group('the request arrived and no answer came:', () {
    codePushServerCommands.forEach((name, arguments) {
      // A command added to the table has to say here what it sends and
      // what it tells the user.
      final (request, advice) = _whenLost[name]!;
      final checkable = _checkable.contains(name);

      test(
          '$name says the request may have reached the server'
          '${checkable ? ', and how to check before running it again' : ''}',
          () async {
        final exitCode = await commandRunner.run(
          ['codepush', ...arguments(scratch)],
        );

        expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
        // The server had the whole request, body included, before the
        // connection went.
        expect(server.requests.last, startsWith(request));
        expect(
          server.bodySizes.last,
          request.startsWith('GET ') ? 0 : greaterThan(0),
        );

        final lines = shown.last.split('\n');
        expect(lines, hasLength(3), reason: shown.last);
        expect(lines[0], lostLine(prefix: 'fail: '));
        expect(lines[1], advice);
        expect(
          advice,
          checkable ? contains('Run "fcp codepush ') : isNot(contains('Run ')),
        );
        expect(lines[2], ifItRepeats);
        expectNoRetryAdviceAndNothingLeaked();
      });
    });

    test('a login says nothing was saved', () async {
      final exitCode = await commandRunner.run([
        'codepush',
        'login',
        '--api-key',
        'key-marker',
        '--server',
        server.address,
      ]);

      expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
      expect(server.requests, ['POST /api/v1/auth/login']);
      final lines = shown.last.split('\n');
      expect(lines, hasLength(3), reason: shown.last);
      expect(lines[0], lostLine(prefix: 'fail: '));
      expect(
        lines[1],
        '$_arrived. Nothing was saved on this machine: the sign-in did not '
        'complete.',
      );
      expect(lines[2], ifItRepeats);
      expectNoRetryAdviceAndNothingLeaked();
      expect(shown.join('\n'), isNot(contains('key-marker')));
      // The earlier login is still the saved one.
      expect(await CodePushClient.getStoredToken(), 'saved-login-marker');
    });

    group('--json stays valid and carries the same sentences on one line', () {
      final commands = <String, List<String>>{
        'account': ['account', '--json'],
        'status': ['status', '--app-id', 'app-1', '--json'],
        'status of one release': [
          'status',
          '--app-id',
          'app-1',
          '--release-id',
          'release-1',
          '--json',
        ],
      };

      commands.forEach((name, arguments) {
        test(name, () async {
          final exitCode = await commandRunner.run(['codepush', ...arguments]);

          expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
          expect(server.requests, isNotEmpty);
          expect(shown.last, startsWith('info: '));
          final payload = json.decode(shown.last.substring('info: '.length))
              as Map<String, dynamic>;
          expect(payload['logged_in'], isFalse);

          final error = payload['error'] as String;
          expect(error, isNot(contains('\n')));
          const tail = ' $_onlyReads $ifItRepeats';
          expect(error, endsWith(tail));
          expect(
            error.substring(0, error.length - tail.length),
            lostLine(),
          );
          expectNoRetryAdviceAndNothingLeaked();
        });
      });
    });
  });

  // "Timed out", "unreachable" and "reset" are raised both while a
  // connection is being opened and on one that is open, so the wording
  // cannot be chosen from the error alone. Here the error is raised
  // while connecting — nothing reaches the stand-in — and the message
  // has to stay the one for a server that was never reached.
  group('nothing was sent, with an error that could be either kind:', () {
    codePushServerCommands.forEach((name, arguments) {
      test('$name says the server could not be reached', () async {
        final network = FailingNetwork(
          const SocketException(
            'Connection reset by peer',
            osError: OSError('Connection reset by peer', 54),
          ),
        );

        final exitCode = await HttpOverrides.runWithHttpOverrides(
          () => commandRunner.run(['codepush', ...arguments(scratch)]),
          network,
        );

        expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
        expect(network.attempts, isNotEmpty);
        expect(server.requests, isEmpty);
        expect(
          shown.last,
          'fail: Could not reach the code push server at ${server.address}: '
          'the connection failed (Connection reset by peer).\n'
          'Check that the address is right, including http:// or https://, '
          'and that the server is running.\n'
          'To use a different server, run "fcp codepush login --server '
          '<url>" or "fcp config set codepush_server <url>". The default is '
          'https://api.codepush.flutterplaza.com.',
        );
        expect(shown.join('\n'), isNot(contains('may have reached')));
      });
    });
  });

  // `patch` and `rollback` send the user to `status`, and `status`
  // stops without an app id. Neither command takes one, so the advice
  // has to carry it: the id `status` itself would find, or — where ids
  // are only ever passed on the command line, as in CI — a placeholder
  // that says what belongs there.
  group('the advice names a status command that can run:', () {
    String adviceOf(String name) {
      final lines = shown.last.split('\n');
      expect(lines, hasLength(3), reason: shown.last);
      expect(lines[0], lostLine(prefix: 'fail: '), reason: name);
      expectNoRetryAdviceAndNothingLeaked();
      return lines[1];
    }

    String after(String name, String status) => switch (name) {
          'patch' => '$_arrived: the patch may have been created. Run '
              '"$status" to see the patches of release release-1 before you '
              'run this command again.',
          _ => '$_arrived: the patch may have been deactivated. Run '
              '"$status" to see whether patch patch-1 is still active '
              'before you run this command again.',
        };

    for (final name in ['patch', 'rollback']) {
      test('$name names the recorded app id', () async {
        await F.writeKeyValueToRcConfig(
          File('${F.homeDir()}/${CodePushClient.rcFileName}'),
          'codepush_app_id',
          'app-of-this-machine',
        );
        final arguments = codePushServerCommands[name]!(scratch);

        final exitCode = await commandRunner.run(['codepush', ...arguments]);

        expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
        expect(
          adviceOf(name),
          after(name, 'fcp codepush status --app-id app-of-this-machine'),
        );
      });

      test('$name says where the app id goes when none is recorded', () async {
        final arguments = codePushServerCommands[name]!(scratch);

        final exitCode = await commandRunner.run(['codepush', ...arguments]);

        expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
        expect(
          adviceOf(name),
          after(name, 'fcp codepush status --app-id <your app id>'),
        );
      });
    }
  });
}
