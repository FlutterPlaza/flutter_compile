import 'dart:io';

import 'package:flutter_compile/src/shared/functions.dart';
import 'package:test/test.dart';

/// Test helper that redirects [F.homeDir] to a temporary directory.
///
/// A fresh home has no saved code push server, so a command run against
/// it resolves the built-in default — the hosted service. While the
/// redirect is in place every [HttpClient] is therefore held to loopback
/// addresses, and [tearDown] fails a test that tried to go anywhere
/// else, even when the code under test swallowed the refusal. Point such
/// a test at a local stub with `CodePushClient.storeServerUrl` instead.
///
/// Usage:
/// ```dart
/// final tempHome = TempHome();
/// setUp(tempHome.setUp);
/// tearDown(tempHome.tearDown);
/// ```
class TempHome {
  late Directory _dir;
  final _loopbackOnly = _LoopbackOnlyHttp();
  HttpOverrides? _previousHttpOverrides;

  String get path => _dir.path;

  void setUp() {
    _dir = Directory.systemTemp.createTempSync('fc_test_');
    F.homeDirOverride = _dir.path;
    _loopbackOnly.refused.clear();
    _previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = _loopbackOnly;
  }

  void tearDown() {
    HttpOverrides.global = _previousHttpOverrides;
    F.homeDirOverride = null;
    // A test that pointed the LEGACY home somewhere must not leak that
    // into the next one — the default (null) makes `legacyHomeDir()`
    // follow `homeDirOverride`, which is what keeps a migration test
    // away from the developer's real `$HOME`.
    F.legacyHomeDirOverride = null;
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);

    // Last, so the cleanup above has already run when this throws.
    final refused = List.of(_loopbackOnly.refused);
    _loopbackOnly.refused.clear();
    if (refused.isNotEmpty) {
      fail(
        'This test tried to reach a server outside this machine: '
        '${refused.join(', ')}. Tests must only talk to a loopback stub — '
        'save its address with CodePushClient.storeServerUrl before the '
        'command runs.',
      );
    }
  }
}

/// Lets an [HttpClient] connect to loopback addresses only, and records
/// every other address it was asked for.
class _LoopbackOnlyHttp extends HttpOverrides {
  final refused = <String>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..findProxy = (uri) {
        if (_isLoopback(uri.host)) return 'DIRECT';
        refused.add('${uri.scheme}://${uri.host}${uri.path}');
        throw SocketException(
          'Refused by the test harness: ${uri.host} is not a loopback '
          'address',
        );
      };
  }

  static bool _isLoopback(String host) =>
      host == 'localhost' ||
      (InternetAddress.tryParse(host)?.isLoopback ?? false);
}
