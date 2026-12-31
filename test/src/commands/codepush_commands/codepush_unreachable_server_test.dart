import 'dart:convert';
import 'dart:io';

import 'package:flutter_compile/src/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

import '../../../helpers/codepush_commands.dart';
import '../../../helpers/network_fakes.dart';
import '../../../helpers/recording_logger.dart';
import '../../../helpers/temp_home.dart';
import '../../../helpers/test_helpers.dart';

/// What every command says when the saved server cannot be reached. The
/// server is a real loopback port with nothing listening on it, so the
/// failure is the one a developer gets, on whichever platform runs this.
void main() {
  final tempHome = TempHome();
  late FlutterCompileCommandRunner commandRunner;
  late List<String> shown;
  late Directory scratch;
  const address = unreachableLoopbackServer;

  setUp(() async {
    tempHome.setUp();
    final fixture = createTestCommandRunner();
    commandRunner = fixture.commandRunner;
    shown = recordOutput(fixture.logger);

    // Logged in, to a server that is not running.
    await CodePushClient.storeToken('saved-login-marker');
    await CodePushClient.storeServerUrl(address);

    scratch = Directory.systemTemp.createTempSync('unreachable_');
  });

  tearDown(() {
    scratch.deleteSync(recursive: true);
    tempHome.tearDown();
  });

  String expectedMessage({String separator = '\n'}) => [
        'Could not reach the code push server at $address: the connection '
            'was refused.',
        'Check that the server is running and that the address is right.',
        'To use a different server, run "fcp codepush login --server <url>" '
            'or "fcp config set codepush_server <url>". The default is '
            'https://api.codepush.flutterplaza.com.',
      ].join(separator);

  /// No exception dump, and never the saved login.
  void expectNothingLeaked() {
    final everything = shown.join('\n');
    expect(everything, isNot(contains('Exception')));
    expect(everything, isNot(contains('errno')));
    expect(everything, isNot(contains('saved-login-marker')));
  }

  codePushServerCommands.forEach((name, arguments) {
    test('$name names the server and the way to choose another', () async {
      final exitCode = await commandRunner.run(
        ['codepush', ...arguments(scratch)],
      );

      expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
      expect(shown.last, 'fail: ${expectedMessage()}');
      expectNothingLeaked();
    });
  });

  // A connection that never opens must not hold a command for as long
  // as the operating system is prepared to wait.
  group('gives up on a connection that does not open in time:', () {
    final commands = <String, List<String> Function(Directory)>{
      ...codePushServerCommands,
      'login': (_) => ['login'],
      'login --api-key': (_) => ['login', '--api-key', 'key-1'],
    };

    commands.forEach((name, arguments) {
      test(name, () async {
        final network = FailingNetwork(
          const SocketException('Connection refused'),
        );

        await HttpOverrides.runWithHttpOverrides(
          () => commandRunner.run(['codepush', ...arguments(scratch)]),
          network,
        );

        expect(network.attempts, isNotEmpty);
        expect(network.clients, isNotEmpty);
        for (final client in network.clients) {
          expect(client.connectionTimeout, CodePushClient.connectDeadline);
        }
      });
    });
  });

  group('--json keeps its shape and carries the same message on one line', () {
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
        expect(shown.last, startsWith('info: '));
        final payload = json.decode(shown.last.substring('info: '.length))
            as Map<String, dynamic>;
        expect(payload['logged_in'], isFalse);
        expect(payload['error'], expectedMessage(separator: ' '));
        expectNothingLeaked();
      });
    });
  });
}
