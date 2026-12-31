import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:flutter_compile/src/commands/codepush_commands/_codepush_shared_args.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/codepush_connection_failure.dart';
import 'package:flutter_compile/src/shared/codepush_server_url.dart';
import 'package:mason_logger/mason_logger.dart';

/// A sign-in request that reached the server leaves nothing there
/// that a second sign-in would repeat.
const _ifSent = IfSent.harmless(
  'Nothing was saved on this machine: the sign-in did not complete.',
);

class CodePushLoginSubCommand extends Command<int> {
  CodePushLoginSubCommand(
    this._logger, {
    Future<void> Function(String url)? openBrowser,
  }) : _openBrowser = openBrowser ?? _openSystemBrowser {
    argParser
      ..addOption(
        'api-key',
        help: 'API key for authentication (skips browser flow).',
      )
      ..addOption(
        'server',
        help: kServerOptionHelp,
      );
  }

  final Logger _logger;

  /// Opens the authorization page. Test seam: a test must not start a
  /// real browser.
  final Future<void> Function(String url) _openBrowser;

  /// Seconds between two polls when the server names none.
  static const defaultPollSeconds = 2;

  /// The seconds to wait between two polls of the browser sign-in, from
  /// the `interval` of the server's answer.
  ///
  /// Held to 1–60. Zero cannot be waited in turns, a negative value
  /// would end the wait before the first poll, and a very large one
  /// would use up the five minutes the sign-in is given without asking
  /// once. A missing or non-numeric value means [defaultPollSeconds].
  static int pollSeconds(Object? fromServer) {
    if (fromServer is! num || fromServer.isNaN) return defaultPollSeconds;
    return fromServer.clamp(1, 60).toInt();
  }

  @override
  final String name = 'login';
  @override
  final String description = 'Authenticate with the code push server.';

  @override
  Future<int> run() => runWith(
        apiKey: argResults?['api-key'] as String?,
        serverUrl: argResults?['server'] as String?,
      );

  /// Runs the login. Also called by the register command, which
  /// forwards its own options.
  ///
  /// The server is the first of: [serverUrl] (`--server`), the saved
  /// server, the hosted default. Whichever it is gets saved once the
  /// login succeeds, so later commands keep using it.
  Future<int> runWith({String? apiKey, String? serverUrl}) async {
    // Checked before anything is sent: a successful login saves the
    // address, and every later command then uses it.
    final refusal = serverUrl == null ? null : serverUrlRefusal(serverUrl);
    if (refusal != null) {
      _logger.err(refusal);
      return ExitCode.usage.code;
    }
    final server = serverUrl == null
        ? await CodePushClient.getServerUrl()
        : normalizeServerUrl(serverUrl);
    _logger.detail('Code push server: ${displayServerUrl(server)}');

    // If --api-key provided, use the direct login flow.
    if (apiKey != null && apiKey.isNotEmpty) {
      return _loginWithApiKey(server, apiKey);
    }

    // Default: browser-based device authorization flow.
    return _loginWithBrowser(server);
  }

  Future<int> _loginWithBrowser(String serverUrl) async {
    _logger.info('Opening browser for authentication...');
    _logger.info('');

    // Step 1: Request a device code.
    final httpClient = CodePushClient.newHttpClient();
    // The spinner while it is running: a failure from then on has to
    // end it, or its message is written into the spinner's own line.
    Progress? waiting;
    try {
      final uri = serverEndpoint(serverUrl, '/api/v1/auth/device');
      final request = await whileConnecting(() => httpClient.postUrl(uri));
      request.headers.set('Content-Type', 'application/json');
      request.write('{}');
      final response = await onceSent(request.close);
      final body =
          await onceSent(() => response.transform(utf8.decoder).join());
      final data = json.decode(body) as Map<String, dynamic>;

      if (response.statusCode != 201) {
        _logger.err('Failed to start login: ${data['error'] ?? 'Unknown'}');
        return ExitCode.software.code;
      }

      final deviceCode = data['device_code'] as String;
      final userCode = data['user_code'] as String;
      final authorizeUrl = data['authorize_url'] as String;
      final interval = pollSeconds(data['interval']);

      // Step 2: Open browser.
      _logger.info('Your authorization code: $userCode');
      _logger.info('');
      _logger.info(
        'Authorization URL (click or copy to use a different browser):',
      );
      _logger.info('  $authorizeUrl');
      _logger.info('');

      try {
        await _openBrowser(authorizeUrl);
        _logger.info('Browser opened. Authorize the CLI there.');
      } catch (_) {
        _logger.info(
          'Could not open browser automatically — use the URL above.',
        );
      }

      _logger.info('');
      final progress = _logger.progress('Waiting for authorization');
      waiting = progress;

      // Step 3: Poll for completion.
      for (var i = 0; i < 300 ~/ interval; i++) {
        await Future<void>.delayed(Duration(seconds: interval));

        final pollUri = serverEndpoint(
          serverUrl,
          '/api/v1/auth/device?device_code=$deviceCode',
        );
        final pollReq = await whileConnecting(() => httpClient.getUrl(pollUri));
        final pollRes = await onceSent(pollReq.close);
        final pollBody =
            await onceSent(() => pollRes.transform(utf8.decoder).join());
        final pollData = json.decode(pollBody) as Map<String, dynamic>;

        final status = pollData['status'] as String? ?? '';

        if (status == 'complete') {
          final token = pollData['token'] as String;
          await CodePushClient.storeToken(token);
          await CodePushClient.storeServerUrl(serverUrl);
          progress.complete('Authenticated successfully');
          waiting = null;

          final user = pollData['user'] as Map<String, dynamic>?;
          if (user != null) {
            _logger.info('  Email: ${user['email']}');
            _logger.info('  Tier:  ${user['tier']}');
          }
          return ExitCode.success.code;
        }

        if (status == 'expired') {
          progress.fail(
            'Authorization expired. Run "fcp codepush login" again.',
          );
          return ExitCode.software.code;
        }

        // status == 'pending' — keep polling.
      }

      progress.fail('Timed out waiting for authorization.');
      return ExitCode.software.code;
    } catch (e) {
      final message = connectionFailureMessage(e, serverUrl, ifSent: _ifSent) ??
          'Login failed: $e';
      if (waiting != null) {
        waiting.fail(message);
      } else {
        _logger.err(message);
      }
      return ExitCode.software.code;
    } finally {
      httpClient.close();
    }
  }

  Future<int> _loginWithApiKey(String serverUrl, String apiKey) async {
    final progress = _logger.progress('Authenticating');
    final client = CodePushClient(serverUrl: serverUrl);

    try {
      final result = await client.login(apiKey);
      final statusCode = result['status_code'] as int;

      if (statusCode != 200) {
        progress.fail(
          'Authentication failed: ${result['error'] ?? 'Unknown error'}',
        );
        return ExitCode.software.code;
      }

      final token = result['token'] as String;
      await CodePushClient.storeToken(token);
      await CodePushClient.storeServerUrl(serverUrl);

      progress.complete('Authenticated successfully');

      final user = result['user'] as Map<String, dynamic>?;
      if (user != null) {
        _logger.info('  Email: ${user['email']}');
        _logger.info('  Tier:  ${user['tier']}');
      }

      return ExitCode.success.code;
    } catch (e) {
      progress.fail(
        connectionFailureMessage(e, serverUrl, ifSent: _ifSent) ??
            'Failed to connect to server: $e',
      );
      return ExitCode.software.code;
    } finally {
      client.close();
    }
  }

  static Future<void> _openSystemBrowser(String url) async {
    if (Platform.isMacOS) {
      await Process.run('open', [url]);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', [url]);
    } else if (Platform.isWindows) {
      await Process.run('start', [url], runInShell: true);
    }
  }
}
