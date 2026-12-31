import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:flutter_compile/src/commands/codepush_commands/_codepush_login.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

import '../../../helpers/recording_logger.dart';
import '../../../helpers/temp_home.dart';
import '../../../helpers/test_helpers.dart';

/// Exposes the command with parsed args so `run()` itself is exercised.
class _ParsedArgsLoginCommand extends CodePushLoginSubCommand {
  _ParsedArgsLoginCommand(super.logger, {super.openBrowser});

  ArgResults? parsedArgs;

  @override
  ArgResults? get argResults => parsedArgs;
}

/// The browser sign-in, end to end against a loopback stand-in for the
/// server. The browser itself is a recorded call: a test must not open
/// one.
void main() {
  final tempHome = TempHome();
  late HttpServer server;
  late String address;
  late List<String> requests;
  late List<String> opened;
  late List<String> shown;
  late MockLogger logger;

  /// How the stand-in answers the "has the user approved yet?" poll.
  late Future<void> Function(HttpRequest request) answerPoll;

  /// The seconds between polls that the stand-in asks for.
  late Object? interval;

  setUp(() async {
    tempHome.setUp();
    logger = MockLogger();
    shown = recordOutput(logger);
    requests = [];
    opened = [];
    // The smallest the command accepts.
    interval = 1;

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    address = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      await request.drain<void>();
      requests.add('${request.method} ${request.uri.path}');
      if (request.method == 'POST') {
        request.response
          ..statusCode = HttpStatus.created
          ..headers.contentType = ContentType.json
          ..write(
            json.encode({
              'device_code': 'device-code-marker',
              'user_code': 'ABCD-1234',
              'authorize_url': '$address/authorize?code=ABCD-1234',
              'interval': interval,
            }),
          );
        await request.response.close();
      } else {
        await answerPoll(request);
      }
    });
  });

  tearDown(() async {
    await server.close(force: true);
    tempHome.tearDown();
  });

  Future<int> runLogin(List<String> args) {
    final command = _ParsedArgsLoginCommand(
      logger,
      openBrowser: (url) async => opened.add(url),
    );
    command.parsedArgs = command.argParser.parse(args);
    return command.run();
  }

  test('signs in, and saves the server it signed in to', () async {
    answerPoll = (request) async {
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(
          json.encode({
            'status': 'complete',
            'token': 'tok-NEW',
            'user': {'email': 'dev@example.com', 'tier': 'hobby'},
          }),
        );
      await request.response.close();
    };

    final exitCode = await runLogin(['--server', address]);

    expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
    expect(
      requests,
      ['POST /api/v1/auth/device', 'GET /api/v1/auth/device'],
    );
    expect(opened, ['$address/authorize?code=ABCD-1234']);
    expect(shown, contains('complete: Authenticated successfully'));
    expect(await CodePushClient.getStoredToken(), 'tok-NEW');
    // Later commands go where the login went.
    expect(await CodePushClient.getServerUrl(), address);
  });

  // The server names the wait between polls. Zero used to end the
  // sign-in with a division error, and a negative value with "timed
  // out" before a single poll.
  for (final unusable in [0, -5]) {
    test(
        'an interval of $unusable from the server still polls, a second '
        'later, and signs in', () async {
      interval = unusable;
      answerPoll = (request) async {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..write(json.encode({'status': 'complete', 'token': 'tok-NEW'}));
        await request.response.close();
      };
      final watch = Stopwatch()..start();

      final exitCode = await runLogin(['--server', address]);

      expect(exitCode, ExitCode.success.code, reason: shown.join('\n'));
      expect(
        requests,
        ['POST /api/v1/auth/device', 'GET /api/v1/auth/device'],
      );
      expect(watch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 1)));
      expect(shown, contains('complete: Authenticated successfully'));
      expect(shown.join('\n'), isNot(contains('Timed out')));
      expect(await CodePushClient.getStoredToken(), 'tok-NEW');
    });
  }

  test(
      'a connection lost while waiting ends the spinner with the message, '
      'and never shows the one-time code in the request', () async {
    answerPoll = (request) async {
      // Hang up without answering.
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
    };

    final exitCode = await runLogin(['--server', address]);

    expect(exitCode, ExitCode.software.code);
    expect(shown, contains('progress: Waiting for authorization'));
    final lines = shown.last.split('\n');
    expect(lines, hasLength(3));
    // The poll had reached the server: this is a lost connection, not
    // a server that could not be reached.
    expect(
      lines[0],
      matches(
        RegExp(
          '^fail: The connection to the code push server at '
          '${RegExp.escape(address)} was lost before its answer arrived'
          r'( \([^()]+\))?\.$',
        ),
      ),
    );
    expect(
      lines[1],
      'The request may have reached the server. Nothing was saved on this '
      'machine: the sign-in did not complete.',
    );
    expect(
      lines[2],
      'If this keeps happening, check that the address is right, including '
      'http:// or https://, and your network connection. To use a different '
      'server, run "fcp codepush login --server <url>" or "fcp config set '
      'codepush_server <url>". The default is '
      'https://api.codepush.flutterplaza.com.',
    );
    final everything = shown.join('\n');
    expect(everything.toLowerCase(), isNot(contains('try again')));
    expect(everything, isNot(contains('device-code-marker')));
    expect(everything, isNot(contains('Exception')));
    expect(await CodePushClient.getStoredToken(), isNull);
  });
}
