import 'dart:convert';
import 'dart:io';

import 'package:flutter_compile/src/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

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

  /// A keypair on disk, so a command that needs one does not generate it.
  File writeKeypair() {
    final dir = Directory(CodePushClient.signingKeyDir())
      ..createSync(recursive: true);
    File('${dir.path}/${CodePushClient.signingPrivateKeyName}')
        .writeAsStringSync('not a real private key\n');
    return File('${dir.path}/${CodePushClient.signingPublicKeyName}')
      ..writeAsStringSync(
        '-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n',
      );
  }

  final commands = <String, List<String> Function()>{
    'account': () => ['account'],
    'status': () => ['status', '--app-id', 'app-1'],
    'apps list': () => ['apps', 'list'],
    'apps create': () => ['apps', 'create', '--name', 'demo'],
    'billing usage': () => ['billing', 'usage'],
    'rollback': () => ['rollback', '--patch-id', 'patch-1'],
    'keys register': () => [
          'keys',
          'register',
          '--app-id',
          'app-1',
          '--public-key',
          writeKeypair().path,
        ],
    'init': () {
      writeKeypair();
      return ['init', '--name', 'demo'];
    },
    'release': () => [
          'release',
          '--app-id',
          'app-1',
          '--version',
          '1.0.0+1',
          '--platform',
          'apk',
          '--flutter-version',
          '3.41.2',
          '--snapshot',
          (File('${scratch.path}/libapp.so')..writeAsBytesSync([1, 2, 3])).path,
        ],
    'patch': () => [
          'patch',
          '--release-id',
          'release-1',
          '--unsigned',
          '--patch-file',
          (File('${scratch.path}/update.bin')..writeAsBytesSync([1, 2, 3]))
              .path,
        ],
  };

  commands.forEach((name, arguments) {
    test('$name names the server and the way to choose another', () async {
      final exitCode = await commandRunner.run(['codepush', ...arguments()]);

      expect(exitCode, ExitCode.software.code, reason: shown.join('\n'));
      expect(shown.last, 'fail: ${expectedMessage()}');
      expectNothingLeaked();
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
