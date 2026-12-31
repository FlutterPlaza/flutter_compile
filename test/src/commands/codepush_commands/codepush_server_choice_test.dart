import 'dart:convert';
import 'dart:io';

import 'package:flutter_compile/src/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/constants.dart';
import 'package:flutter_compile/src/shared/functions.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

import '../../../helpers/network_fakes.dart';
import '../../../helpers/recording_logger.dart';
import '../../../helpers/temp_home.dart';
import '../../../helpers/test_helpers.dart';

/// The hosted service. Spelled out rather than read from the constant:
/// this file is what notices the constant changing.
const _hosted = 'https://api.codepush.flutterplaza.com';

const _remedy = 'To use a different server, run '
    '"fcp codepush login --server <url>" or '
    '"fcp config set codepush_server <url>".';

/// A loopback stand-in for a code push server: it accepts an API-key
/// login and records what it was asked.
class _StubServer {
  _StubServer._(this._server);

  static Future<_StubServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final stub = _StubServer._(server);
    server.listen((request) async {
      await request.drain<void>();
      stub.requests.add('${request.method} ${request.uri.path}');
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          json.encode({
            'token': 'token-from-${server.port}',
            'user': {'email': 'dev@example.com', 'tier': 'hobby'},
          }),
        );
      await request.response.close();
    });
    return stub;
  }

  final HttpServer _server;
  final requests = <String>[];

  String get url => 'http://127.0.0.1:${_server.port}';
  String get token => 'token-from-${_server.port}';

  Future<void> close() => _server.close(force: true);
}

void main() {
  final tempHome = TempHome();
  late FlutterCompileCommandRunner commandRunner;
  late List<String> shown;

  setUp(() {
    // A fresh home: nothing saved, not logged in.
    tempHome.setUp();
    final fixture = createTestCommandRunner();
    commandRunner = fixture.commandRunner;
    shown = recordOutput(fixture.logger);
  });

  tearDown(tempHome.tearDown);

  File rcFile() => File('${F.homeDir()}/${CodePushClient.rcFileName}');

  group('the default server', () {
    test('is the hosted service', () {
      expect(Constants.codePushDefaultServer, _hosted);
    });

    test('is what a machine with nothing saved resolves', () async {
      expect(await CodePushClient.getServerUrl(), _hosted);
    });

    test('gives way to a saved server', () async {
      await CodePushClient.storeServerUrl('http://127.0.0.1:4010');

      expect(await CodePushClient.getServerUrl(), 'http://127.0.0.1:4010');
    });

    test('`fcp config set codepush_server <url>` saves a server', () async {
      final exitCode = await commandRunner.run(
        ['config', 'set', 'codepush_server', 'http://127.0.0.1:4011'],
      );

      expect(exitCode, ExitCode.success.code);
      expect(await CodePushClient.getServerUrl(), 'http://127.0.0.1:4011');
    });

    test('a blank saved value reads as nothing saved', () async {
      await CodePushClient.storeServerUrl('   ');

      expect(await CodePushClient.getServerUrl(), _hosted);
    });
  });

  group('which server a login uses', () {
    late _StubServer given;
    late _StubServer saved;

    setUp(() async {
      given = await _StubServer.start();
      saved = await _StubServer.start();
      addTearDown(given.close);
      addTearDown(saved.close);
    });

    for (final command in ['login', 'register']) {
      test('$command --server wins over the saved server, and is saved',
          () async {
        await CodePushClient.storeServerUrl(saved.url);

        final exitCode = await commandRunner.run(
          ['codepush', command, '--api-key', 'key-1', '--server', given.url],
        );

        expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
        expect(given.requests, ['POST /api/v1/auth/login']);
        expect(saved.requests, isEmpty);
        expect(await CodePushClient.getServerUrl(), given.url);
        expect(await CodePushClient.getStoredToken(), given.token);
      });

      test('$command without --server uses the saved server, and keeps it',
          () async {
        await CodePushClient.storeServerUrl(saved.url);

        final exitCode = await commandRunner.run(
          ['codepush', command, '--api-key', 'key-1'],
        );

        expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
        expect(saved.requests, ['POST /api/v1/auth/login']);
        expect(await CodePushClient.getServerUrl(), saved.url);
        expect(await CodePushClient.getStoredToken(), saved.token);
      });
    }

    // Nothing is listening for these: every attempt is stopped before it
    // leaves the machine, and where it was headed is what is asserted.
    final unconfigured = <String, (List<String>, String)>{
      'login': (['login'], '/api/v1/auth/device'),
      'login --api-key': (
        ['login', '--api-key', 'key-1'],
        '/api/v1/auth/login',
      ),
      'register': (['register'], '/api/v1/auth/device'),
      'register --api-key': (
        ['register', '--api-key', 'key-1'],
        '/api/v1/auth/login',
      ),
    };
    unconfigured.forEach((name, row) {
      test('$name with nothing saved goes to the hosted service', () async {
        final network = FailingNetwork(
          const SocketException("Failed host lookup: 'nowhere'"),
        );

        final exitCode = await HttpOverrides.runWithHttpOverrides(
          () => commandRunner.run(['codepush', ...row.$1]),
          network,
        );

        expect(network.attempts, ['$_hosted${row.$2}']);
        // A login that failed leaves the machine as it was.
        expect(exitCode, ExitCode.software.code);
        expect(rcFile().existsSync(), isFalse);
      });
    });
  });

  // With the hosted service as the default, a machine that was never
  // set up has somewhere real to send things. Signing in is the only
  // thing it may send: every other command stops at the missing login.
  group('on a machine that never signed in, nothing is sent by', () {
    final commands = <String, List<String>>{
      'account': ['account'],
      'account --json': ['account', '--json'],
      'status': ['status', '--app-id', 'app-1'],
      'status --json': ['status', '--app-id', 'app-1', '--json'],
      'apps list': ['apps', 'list'],
      'apps create': ['apps', 'create', '--name', 'demo'],
      'billing usage': ['billing', 'usage'],
      'rollback': ['rollback', '--patch-id', 'patch-1'],
      'keys register': ['keys', 'register', '--app-id', 'app-1'],
      'init': ['init', '--name', 'demo'],
      'release': [
        'release',
        '--app-id',
        'app-1',
        '--version',
        '1.0.0+1',
        '--platform',
        'apk',
      ],
      'release --build': [
        'release',
        '--build',
        '--app-id',
        'app-1',
        '--version',
        '1.0.0+1',
        '--platform',
        'apk',
      ],
      'patch': ['patch', '--release-id', 'release-1'],
      'patch --build': ['patch', '--build', '--release-id', 'release-1'],
      'logout': ['logout'],
    };

    commands.forEach((name, arguments) {
      test(name, () async {
        final network = FailingNetwork(
          const SocketException("Failed host lookup: 'nowhere'"),
        );

        await HttpOverrides.runWithHttpOverrides(
          () => commandRunner.run(['codepush', ...arguments]),
          network,
        );

        expect(network.attempts, isEmpty);
        if (name != 'logout') {
          expect(
            shown.join('\n'),
            anyOf(contains('Not logged in'), contains('"logged_in":false')),
          );
        }
      });
    });
  });

  group('a login that cannot connect', () {
    test('on a fresh machine names the default server and the way out',
        () async {
      final exitCode = await HttpOverrides.runWithHttpOverrides(
        () => commandRunner.run(['codepush', 'login']),
        FailingNetwork(
          const SocketException(
            "Failed host lookup: 'api.codepush.flutterplaza.com'",
            osError: OSError('nodename nor servname provided', 8),
          ),
        ),
      );

      expect(exitCode, ExitCode.software.code);
      expect(
        shown.last,
        'err: Could not reach the code push server at $_hosted (the '
        'default): its host name could not be found.\n'
        'Check your internet connection, then try again.\n'
        '$_remedy',
      );
    });

    // Each row: the failure as the platform raises it, and how the
    // command describes it.
    final failures = <String, (Exception, String)>{
      'refused': (
        const SocketException(
          'Connection refused',
          osError: OSError('Connection refused', 61),
        ),
        'the connection was refused',
      ),
      'unreachable': (
        const SocketException(
          'Network is unreachable',
          osError: OSError('Network is unreachable', 51),
        ),
        'there is no network route to it',
      ),
      'host not found': (
        const SocketException("Failed host lookup: 'push.example.invalid'"),
        'its host name could not be found',
      ),
      'timed out': (
        const SocketException(
          'HTTP connection timed out after 0:00:30.000000, '
          'host: push.example.invalid, port: 443',
        ),
        'it did not answer in time',
      ),
      'TLS': (
        const HandshakeException('Handshake error in client'),
        'a secure connection could not be set up (Handshake error in '
            'client)',
      ),
    };
    failures.forEach((name, row) {
      for (final apiKey in [true, false]) {
        test('$name${apiKey ? ', --api-key' : ''}', () async {
          final exitCode = await HttpOverrides.runWithHttpOverrides(
            () => commandRunner.run([
              'codepush',
              'login',
              if (apiKey) ...['--api-key', 'typed-key-marker'],
              '--server',
              'https://push.example.invalid',
            ]),
            FailingNetwork(row.$1),
          );

          expect(exitCode, ExitCode.software.code);
          final lines = shown.last.split('\n');
          expect(
            lines.first,
            '${apiKey ? 'fail' : 'err'}: Could not reach the code push '
            'server at https://push.example.invalid: ${row.$2}.',
          );
          expect(lines[1], startsWith('Check '));
          expect(lines[2], '$_remedy The default is $_hosted.');
          expect(lines, hasLength(3));
          // No exception dump, and never what was typed as the key.
          final everything = shown.join('\n');
          expect(everything, isNot(contains('Exception')));
          expect(everything, isNot(contains('typed-key-marker')));
          expect(rcFile().existsSync(), isFalse);
        });
      }
    });

    test('a refused connection, for real: nothing listens on the port',
        () async {
      const address = unreachableLoopbackServer;

      final exitCode = await commandRunner.run(
        [
          'codepush',
          'login',
          '--api-key',
          'typed-key-marker',
          '--server',
          address
        ],
      );

      expect(exitCode, ExitCode.software.code);
      expect(
        shown.last,
        'fail: Could not reach the code push server at $address: the '
        'connection was refused.\n'
        'Check that the server is running and that the address is right.\n'
        '$_remedy The default is $_hosted.',
      );
    });

    test('a rejected key keeps its own wording', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.contentType = ContentType.json
          ..write('{"error":"Invalid API key"}');
        await request.response.close();
      });

      final exitCode = await commandRunner.run([
        'codepush',
        'login',
        '--api-key',
        'key-1',
        '--server',
        'http://127.0.0.1:${server.port}',
      ]);

      expect(exitCode, ExitCode.software.code);
      expect(shown.last, 'fail: Authentication failed: Invalid API key');
    });
  });

  group('--server help', () {
    test('login and register describe the same order, and the real commands',
        () {
      final codepush = commandRunner.commands['codepush']!;
      final login = codepush.subcommands['login']!.argParser.options['server']!;
      final register =
          codepush.subcommands['register']!.argParser.options['server']!;

      expect(register.help, login.help);
      // An option default would always win over the saved server.
      expect(login.defaultsTo, isNull);
      expect(register.defaultsTo, isNull);
      expect(login.help, contains(_hosted));
      expect(login.help, contains('fcp config set codepush_server <url>'));
      expect(login.help, isNot(contains('fcp codepush config')));
      expect(login.help, isNot(contains('localhost')));
    });
  });
}
