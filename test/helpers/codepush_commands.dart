import 'dart:io';

import 'package:flutter_compile/src/shared/codepush_client.dart';

/// Every code push command that sends a request once a login is saved,
/// by name, with the arguments that take it straight to that request:
/// no build, no project, no prompt.
///
/// Build the arguments inside a test, after the temporary home is in
/// place — the signing keypair two of the commands need is written
/// there, and the files `release` and `patch` upload go into the
/// scratch directory that is passed in.
final codePushServerCommands = <String, List<String> Function(Directory)>{
  'account': (_) => ['account'],
  'status': (_) => ['status', '--app-id', 'app-1'],
  'apps list': (_) => ['apps', 'list'],
  'apps create': (_) => ['apps', 'create', '--name', 'demo'],
  'billing usage': (_) => ['billing', 'usage'],
  'rollback': (_) => ['rollback', '--patch-id', 'patch-1'],
  'keys register': (_) => [
        'keys',
        'register',
        '--app-id',
        'app-1',
        '--public-key',
        _writeKeypair().path,
      ],
  'init': (_) {
    _writeKeypair();
    return ['init', '--name', 'demo'];
  },
  'release': (scratch) => [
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
  'patch': (scratch) => [
        'patch',
        '--release-id',
        'release-1',
        '--unsigned',
        '--patch-file',
        (File('${scratch.path}/update.bin')..writeAsBytesSync([1, 2, 3])).path,
      ],
};

/// A keypair on disk, so a command that needs one does not generate
/// it. Returns the public key.
File _writeKeypair() {
  final dir = Directory(CodePushClient.signingKeyDir())
    ..createSync(recursive: true);
  File('${dir.path}/${CodePushClient.signingPrivateKeyName}')
      .writeAsStringSync('not a real private key\n');
  return File('${dir.path}/${CodePushClient.signingPublicKeyName}')
    ..writeAsStringSync(
      '-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n',
    );
}
