import 'dart:io';

import 'package:args/args.dart';
import 'package:flutter_compile/src/commands/codepush_commands/_codepush_patch.dart';
import 'package:flutter_compile/src/shared/codepush_artifact_manager.dart';
import 'package:flutter_compile/src/shared/codepush_build_service.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../../../helpers/temp_home.dart';

class _MockLogger extends Mock implements Logger {}

class _MockProgress extends Mock implements Progress {}

class _MockBuildService extends Mock implements CodePushBuildService {}

class _FakeArtifactManager extends Fake implements CodePushArtifactManager {}

/// Exposes the command with parsed args so [CodePushPatchSubCommand.run]
/// itself can be exercised — what this file pins is WHERE in `run()` the
/// `--baseline` verdict lands, and a direct call would see a null
/// `argResults`.
class _ParsedArgsPatchCommand extends CodePushPatchSubCommand {
  _ParsedArgsPatchCommand(super.logger, {super.buildService});

  ArgResults? parsedArgs;

  @override
  ArgResults? get argResults => parsedArgs;
}

/// One request the stub server received.
typedef _Seen = ({String method, String path});

void main() {
  final tempHome = TempHome();
  late Directory scratch;
  late File baseline;
  late File patch;
  late _MockLogger logger;
  late _MockBuildService buildService;
  late HttpServer server;
  late List<_Seen> seen;
  late int serverStatus;

  setUpAll(() {
    registerFallbackValue(_FakeArtifactManager());
  });

  setUp(() async {
    // A fresh home: NOT logged in and no signing key, until a test
    // says otherwise.
    tempHome.setUp();

    // Every request `run()` can make goes to this loopback server, never
    // to a real one: the saved server URL lives in the temp home. It
    // records what it is asked, which is how "nothing was sent" is
    // observed rather than assumed.
    seen = [];
    serverStatus = HttpStatus.unauthorized;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      seen.add((method: request.method, path: request.uri.path));
      request.response
        ..statusCode = serverStatus
        ..headers.contentType = ContentType.json
        ..write('{}');
      await request.response.close();
    });
    await CodePushClient.storeServerUrl('http://127.0.0.1:${server.port}');

    scratch = Directory.systemTemp.createTempSync('patch_run_');
    baseline = File('${scratch.path}/baseline.bin')..writeAsBytesSync([1, 2]);
    patch = File('${scratch.path}/update.bin')..writeAsBytesSync([3, 4, 5]);
    addTearDown(() async {
      await server.close(force: true);
      scratch.deleteSync(recursive: true);
      tempHome.tearDown();
    });

    logger = _MockLogger();
    final progress = _MockProgress();
    when(() => logger.progress(any())).thenReturn(progress);
    when(() => logger.detail(any())).thenReturn(null);
    when(() => logger.info(any())).thenReturn(null);
    when(() => logger.err(any())).thenReturn(null);
    when(() => logger.warn(any())).thenReturn(null);
    when(() => progress.fail(any())).thenReturn(null);
    when(() => progress.complete(any())).thenReturn(null);

    buildService = _MockBuildService();
  });

  Future<int> runPatch(List<String> args) {
    final command = _ParsedArgsPatchCommand(
      logger,
      buildService: buildService,
    );
    command.parsedArgs = command.argParser.parse(args);
    return command.run();
  }

  Future<void> logIn() => CodePushClient.storeToken('test-token');

  List<String> requests() => [for (final r in seen) '${r.method} ${r.path}'];

  /// The refusal, and nothing else: one error, no advisory, no build
  /// step, no request.
  void expectRefused(int exitCode) {
    expect(exitCode, ExitCode.usage.code);
    verify(
      () => logger.err(CodePushPatchSubCommand.baselineUnsupportedMessage),
    ).called(1);
    verifyNever(() => logger.err(any()));
    verifyNever(() => logger.warn(any()));
    verifyNever(() => logger.progress(any()));
    verifyZeroInteractions(buildService);
    expect(requests(), isEmpty);
  }

  // No login, no signing key, no `--unsigned`: a command line that
  // every other precondition would stop. The controls below show which.
  const buildArgs = ['--release-id', 'rel-1', '--build'];

  group('--baseline is refused before anything else', () {
    final spellings = <String, List<String> Function(String path)>{
      'a separate value': (path) => ['--baseline', path],
      'the = form': (path) => ['--baseline=$path'],
      'a file that does not exist': (_) =>
          ['--baseline', '/definitely/not/there.bin'],
      'an empty value': (_) => ['--baseline', ''],
      'an empty = form': (_) => ['--baseline='],
    };

    for (final platform in ['apk', 'ios']) {
      for (final spelling in spellings.entries) {
        test('--build, $platform, ${spelling.key}', () async {
          expectRefused(
            await runPatch([
              ...buildArgs,
              '--platform',
              platform,
              ...spelling.value(baseline.path),
            ]),
          );
        });
      }
    }

    test('--build, with the option ahead of it', () async {
      expectRefused(
        await runPatch(['--baseline', baseline.path, ...buildArgs]),
      );
    });

    test(
        r'`--baseline $UNSET --build`: an unset, unquoted variable hands '
        '--build to the option as its value', () async {
      // The parser reads this as "no build". Without the refusal the
      // run goes on to look for a patch file left by an earlier build
      // and uploads that.
      expectRefused(
        await runPatch(['--release-id', 'rel-1', '--baseline', '--build']),
      );
    });

    test('--patch-file x --baseline y, without --build', () async {
      expectRefused(
        await runPatch([
          '--release-id',
          'rel-1',
          '--patch-file',
          patch.path,
          '--baseline',
          baseline.path,
        ]),
      );
    });

    test('--baseline y on its own', () async {
      expectRefused(await runPatch(['--baseline', baseline.path]));
    });

    test('an empty value without --build', () async {
      expectRefused(
        await runPatch([
          '--release-id',
          'rel-1',
          '--patch-file',
          patch.path,
          '--baseline',
          '',
        ]),
      );
    });

    test('logged in and allowed to upload unsigned: refused all the same',
        () async {
      await logIn();
      expectRefused(
        await runPatch([
          ...buildArgs,
          '--unsigned',
          '--platform',
          'apk',
          '--baseline',
          baseline.path,
        ]),
      );
    });
  });

  // What makes the assertions above able to fail: without `--baseline`
  // the same command lines DO end at the checks the refusal is said to
  // come ahead of, and this harness DOES see the requests and the
  // build-service calls of a run that is not refused.
  group('controls, without --baseline', () {
    test('not logged in: the login check answers', () async {
      final exitCode = await runPatch([...buildArgs, '--platform', 'apk']);

      expect(exitCode, ExitCode.software.code);
      verify(
        () => logger.err(any(that: contains('Not logged in'))),
      ).called(1);
      expect(requests(), isEmpty);
    });

    test('logged in, no signing key: the signing precondition answers',
        () async {
      await logIn();

      final exitCode = await runPatch([...buildArgs, '--platform', 'apk']);

      expect(exitCode, ExitCode.software.code);
      verify(
        () => logger.err(CodePushPatchSubCommand.missingSigningKeyMessage),
      ).called(1);
      expect(requests(), isEmpty);
    });

    test('--build goes on to the server and into the build', () async {
      await logIn();
      serverStatus = HttpStatus.ok;
      when(
        () => buildService.resolveFlutterVersion(
          explicit: any(named: 'explicit'),
          buildPlatform: any(named: 'buildPlatform'),
          artifactManager: any(named: 'artifactManager'),
        ),
      ).thenAnswer((_) async => null);

      final exitCode = await runPatch([
        ...buildArgs,
        '--unsigned',
        '--platform',
        'apk',
      ]);

      // Ends at the first build step, which the stub declines.
      expect(exitCode, ExitCode.usage.code);
      verify(
        () => logger.err(any(that: contains('Could not resolve Flutter SDK'))),
      ).called(1);
      expect(
        requests(),
        ['GET /api/v1/account', 'GET /api/v1/releases'],
      );
      verify(
        () => buildService.resolveFlutterVersion(
          explicit: any(named: 'explicit'),
          buildPlatform: 'apk',
          artifactManager: any(named: 'artifactManager'),
        ),
      ).called(1);
    });

    test('--patch-file goes on to the upload', () async {
      await logIn();

      final exitCode = await runPatch([
        '--release-id',
        'rel-1',
        '--unsigned',
        '--patch-file',
        patch.path,
      ]);

      // The stub server's 401 on the upload is how this run ends.
      expect(exitCode, ExitCode.software.code);
      expect(requests(), contains('POST /api/v1/patches'));
    });
  });
}
