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

const _hosted = 'https://api.codepush.flutterplaza.com';

/// How to replace an address that cannot be used.
const _saveAFullAddress = 'Save a full address, for example $_hosted (the '
    'default), with "fcp config set codepush_server <url>" or "fcp codepush '
    'login --server <url>".';

/// The form of the saved server address: every request is built by
/// putting a path after it, so a trailing slash, or a value that is not
/// an address at all, must not reach that step as it was typed.
void main() {
  final tempHome = TempHome();
  late FlutterCompileCommandRunner commandRunner;
  late List<String> shown;

  setUp(() {
    tempHome.setUp();
    final fixture = createTestCommandRunner();
    commandRunner = fixture.commandRunner;
    shown = recordOutput(fixture.logger);
  });

  tearDown(tempHome.tearDown);

  File rcFile() => File('${F.homeDir()}/${CodePushClient.rcFileName}');

  /// Writes the value as an earlier version, or an editor, would have:
  /// unchecked.
  Future<void> saveByHand(String value) =>
      F.writeKeyValueToRcConfig(rcFile(), 'codepush_server', value);

  Future<String?> savedServer() =>
      F.readValueForKeyFromRcConfig(rcFile(), 'codepush_server');

  /// Stops every request before it leaves, and records where it was
  /// going.
  FailingNetwork refusingNetwork() => FailingNetwork(
        const SocketException(
          'Connection refused',
          osError: OSError('Connection refused', 61),
        ),
      );

  group('an address that was saved with a trailing slash', () {
    late WireServer server;

    setUp(() async {
      server = await WireServer.answering(
        (_) => WireAnswer.json(200, {
          'token': 'token-from-stub',
          'user': {'email': 'dev@example.com', 'tier': 'hobby'},
          'apps': <Object>[],
        }),
      );
      addTearDown(server.close);
      await CodePushClient.storeToken('saved-login-marker');
    });

    // How the address was written -> the path its requests start with.
    final written = <String, (String Function(String), String)>{
      'one slash': ((address) => '$address/', ''),
      'several slashes': ((address) => '$address///', ''),
      'capitals and a slash': (
        (address) => '${address.replaceFirst('http', 'HTTP')}/',
        '',
      ),
      'a base path and a slash': ((address) => '$address/base/', '/base'),
    };

    written.forEach((name, row) {
      test('$name: requests go to the same paths', () async {
        await saveByHand(row.$1(server.address));

        // One command that goes through the shared client, one that
        // builds its own request.
        expect(
          await commandRunner.run(['codepush', 'account']),
          ExitCode.success.code,
          reason: shown.join('\n'),
        );
        expect(
          await commandRunner.run(['codepush', 'apps', 'list']),
          ExitCode.success.code,
          reason: shown.join('\n'),
        );

        expect(server.requests, [
          'GET ${row.$2}/api/v1/account',
          'GET ${row.$2}/api/v1/apps',
        ]);
      });
    });

    test('login --server with a slash signs in, and saves it without',
        () async {
      final exitCode = await commandRunner.run([
        'codepush',
        'login',
        '--api-key',
        'key-1',
        '--server',
        '${server.address}/',
      ]);

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      expect(server.requests, ['POST /api/v1/auth/login']);
      expect(await savedServer(), server.address);
    });
  });

  group('the hosted address, saved with a slash or in capitals', () {
    for (final written in [
      '$_hosted/',
      'HTTPS://API.CodePush.FlutterPlaza.com',
    ]) {
      test('"$written" is still the default', () async {
        await CodePushClient.storeToken('saved-login-marker');
        await saveByHand(written);
        final network = refusingNetwork();

        final exitCode = await HttpOverrides.runWithHttpOverrides(
          () => commandRunner.run(['codepush', 'account']),
          network,
        );

        expect(exitCode, ExitCode.software.code);
        expect(network.attempts, ['$_hosted/api/v1/account']);
        expect(
          shown.last,
          'fail: Could not reach the code push server at $_hosted (the '
          'default): the connection was refused.\n'
          'Check your network connection, VPN or proxy, then try again.\n'
          'To use a different server, run "fcp codepush login --server '
          '<url>" or "fcp config set codepush_server <url>".',
        );
      });
    }
  });

  group('fcp config set codepush_server', () {
    test('saves the address in the form the commands use', () async {
      final exitCode = await commandRunner.run(
        ['config', 'set', 'codepush_server', 'HTTP://127.0.0.1:4011/'],
      );

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      expect(await savedServer(), 'http://127.0.0.1:4011');
      expect(
          shown, contains('info: Set codepush_server:http://127.0.0.1:4011'));
      expect(await CodePushClient.getServerUrl(), 'http://127.0.0.1:4011');
    });

    test('leaves the value of any other key as it was given', () async {
      final exitCode = await commandRunner.run(
        ['config', 'set', 'engine', '/tmp/engine/'],
      );

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      expect(
        await F.readValueForKeyFromRcConfig(rcFile(), 'engine_path'),
        '/tmp/engine/',
      );
    });

    // What is given -> (how it is shown, what is wrong with it).
    const refused = <String, (String, String)>{
      'localhost:8090': (
        ' "localhost:8090"',
        'it must start with http:// or https://',
      ),
      'api.codepush.flutterplaza.com': (
        ' "api.codepush.flutterplaza.com"',
        'it must start with http:// or https://',
      ),
      'ftp://push.example.invalid': (
        ' "ftp://push.example.invalid"',
        'it must start with http:// or https://',
      ),
      'http://': (' "http://"', 'it has no host name'),
      'http://push example.invalid': (
        ' "http://push example.invalid"',
        'it contains white space',
      ),
      'http://localhost:8090?key=query-marker': (
        ' "http://localhost:8090"',
        'it must not contain "?" or "#" (what follows them is not shown '
            'here)',
      ),
      '': ('', 'it is empty'),
    };

    refused.forEach((given, row) {
      test('refuses "$given" and saves nothing', () async {
        await saveByHand('http://127.0.0.1:4010');
        final before = rcFile().readAsStringSync();

        final exitCode = await commandRunner.run(
          ['config', 'set', 'codepush_server', given],
        );

        expect(exitCode, ExitCode.usage.code, reason: shown.join('\n'));
        expect(
          shown.last,
          'err: The code push server address${row.$1} cannot be used: '
          '${row.$2}. Give the full address, for example $_hosted (the '
          'default). Nothing was saved.',
        );
        expect(shown.join('\n'), isNot(contains('query-marker')));
        expect(rcFile().readAsStringSync(), before);
      });
    });
  });

  group('--server', () {
    // What is given -> (how it is shown, what is wrong with it).
    const refused = <String, (String, String)>{
      'localhost:8090': (
        ' "localhost:8090"',
        'it must start with http:// or https://',
      ),
      'api.codepush.flutterplaza.com': (
        ' "api.codepush.flutterplaza.com"',
        'it must start with http:// or https://',
      ),
      'http://': (' "http://"', 'it has no host name'),
      '': ('', 'it is empty'),
    };

    for (final command in ['login', 'register']) {
      for (final apiKey in [false, true]) {
        refused.forEach((given, row) {
          test(
              '$command${apiKey ? ' --api-key' : ''} refuses "$given" before '
              'anything is sent', () async {
            final network = refusingNetwork();

            final exitCode = await HttpOverrides.runWithHttpOverrides(
              () => commandRunner.run([
                'codepush',
                command,
                if (apiKey) ...['--api-key', 'key-marker'],
                '--server',
                given,
              ]),
              network,
            );

            expect(exitCode, ExitCode.usage.code, reason: shown.join('\n'));
            expect(
              shown.last,
              'err: The code push server address${row.$1} cannot be used: '
              '${row.$2}. Give the full address, for example $_hosted (the '
              'default).',
            );
            expect(network.attempts, isEmpty);
            expect(rcFile().existsSync(), isFalse);
          });
        });
      }
    }
  });

  // A value an earlier version saved unchecked, or an edit by hand.
  group('a saved address that cannot be used', () {
    late Directory scratch;

    setUp(() async {
      scratch = Directory.systemTemp.createTempSync('address_');
      addTearDown(() => scratch.deleteSync(recursive: true));
      await CodePushClient.storeToken('saved-login-marker');
    });

    // What was saved -> the two sentences every command answers with.
    const saved = <String, String>{
      'localhost:8090': 'The code push server address "localhost:8090" '
          'cannot be used: it must start with http:// or https://.',
      'http://127.0.0.1:1/?key=query-marker':
          'The code push server address "http://127.0.0.1:1/" cannot be '
              'used: it must not contain "?" or "#" (what follows them is '
              'not shown here).',
    };

    saved.forEach((address, whatIsWrong) {
      codePushServerCommands.forEach((name, arguments) {
        test('"$address": $name says what is wrong with it, and sends nothing',
            () async {
          await saveByHand(address);
          final network = refusingNetwork();

          final exitCode = await HttpOverrides.runWithHttpOverrides(
            () => commandRunner.run(['codepush', ...arguments(scratch)]),
            network,
          );

          expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
          expect(shown.last, 'fail: $whatIsWrong\n$_saveAFullAddress');
          expect(network.attempts, isEmpty);
          final everything = shown.join('\n');
          expect(everything, isNot(contains('Exception')));
          expect(everything, isNot(contains('Invalid argument')));
          expect(everything, isNot(contains('query-marker')));
          expect(everything, isNot(contains('saved-login-marker')));
        });
      });

      test('"$address": account --json carries the same on one line', () async {
        await saveByHand(address);
        final network = refusingNetwork();

        final exitCode = await HttpOverrides.runWithHttpOverrides(
          () => commandRunner.run(['codepush', 'account', '--json']),
          network,
        );

        expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
        final payload = json.decode(shown.last.substring('info: '.length))
            as Map<String, dynamic>;
        expect(payload['logged_in'], isFalse);
        expect(payload['error'], '$whatIsWrong $_saveAFullAddress');
        expect(network.attempts, isEmpty);
      });

      for (final apiKey in [false, true]) {
        test(
            '"$address": login${apiKey ? ' --api-key' : ''} without --server '
            'says the same, and sends nothing', () async {
          await saveByHand(address);
          final network = refusingNetwork();

          final exitCode = await HttpOverrides.runWithHttpOverrides(
            () => commandRunner.run([
              'codepush',
              'login',
              if (apiKey) ...['--api-key', 'key-marker'],
            ]),
            network,
          );

          expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
          expect(
            shown.last,
            '${apiKey ? 'fail' : 'err'}: $whatIsWrong\n$_saveAFullAddress',
          );
          expect(network.attempts, isEmpty);
          expect(await savedServer(), address);
        });
      }
    });
  });
}
