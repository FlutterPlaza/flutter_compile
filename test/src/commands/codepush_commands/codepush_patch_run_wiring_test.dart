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
typedef _Seen = ({String method, String path, List<int> body});

void main() {
  final tempHome = TempHome();
  late Directory scratch;
  late File baseline;
  late _MockLogger logger;
  late _MockBuildService buildService;
  late HttpServer server;
  late List<_Seen> seen;
  late int serverStatus;

  setUpAll(() {
    registerFallbackValue(_FakeArtifactManager());
  });

  setUp(() async {
    tempHome.setUp();
    await CodePushClient.storeToken('test-token');

    // Every request `run()` can make goes to this loopback server, never
    // to a real one: the saved server URL lives in the temp home. It
    // records what it is asked, which is how "nothing was uploaded" is
    // observed rather than assumed.
    seen = [];
    serverStatus = HttpStatus.unauthorized;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = await request.fold<List<int>>(
        <int>[],
        (all, chunk) => all..addAll(chunk),
      );
      seen.add((method: request.method, path: request.uri.path, body: body));
      request.response
        ..statusCode = serverStatus
        ..headers.contentType = ContentType.json
        ..write('{}');
      await request.response.close();
    });
    await CodePushClient.storeServerUrl('http://127.0.0.1:${server.port}');

    scratch = Directory.systemTemp.createTempSync('patch_run_');
    baseline = File('${scratch.path}/baseline.bin')..writeAsBytesSync([1, 2]);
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

  List<String> requests() => [for (final r in seen) '${r.method} ${r.path}'];

  // `--unsigned`: the temp home holds no signing key, and the signing
  // precondition runs before the `--baseline` check.
  const buildArgs = ['--release-id', 'rel-1', '--build', '--unsigned'];

  group('--build --baseline', () {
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
        test(
            '$platform, ${spelling.key}: refused before any build step or '
            'request', () async {
          final exitCode = await runPatch([
            ...buildArgs,
            '--platform',
            platform,
            ...spelling.value(baseline.path),
          ]);

          expect(exitCode, ExitCode.usage.code);
          verify(
            () => logger.err(
              CodePushPatchSubCommand.baselineUnsupportedMessage,
            ),
          ).called(1);
          // Nothing was built …
          verifyZeroInteractions(buildService);
          verifyNever(() => logger.progress(any()));
          // … and nothing was sent: not the upload, and not the login
          // or release lookups that precede a build either.
          expect(requests(), isEmpty);
        });
      }
    }

    test('the option ahead of --build is refused the same way', () async {
      final exitCode = await runPatch([
        '--baseline',
        baseline.path,
        ...buildArgs,
        '--platform',
        'apk',
      ]);

      expect(exitCode, ExitCode.usage.code);
      verify(
        () => logger.err(CodePushPatchSubCommand.baselineUnsupportedMessage),
      ).called(1);
      verifyZeroInteractions(buildService);
      expect(requests(), isEmpty);
    });

    test(
        'control: without --baseline the same command goes on to the '
        'server and into the build', () async {
      // What makes the "nothing ran" assertions above able to fail: this
      // harness does see the requests and the build-service calls of a
      // run that is not refused.
      serverStatus = HttpStatus.ok;
      when(
        () => buildService.resolveFlutterVersion(
          explicit: any(named: 'explicit'),
          buildPlatform: any(named: 'buildPlatform'),
          artifactManager: any(named: 'artifactManager'),
        ),
      ).thenAnswer((_) async => null);

      final exitCode = await runPatch([...buildArgs, '--platform', 'apk']);

      // Ends at the first build step, which the stub declines.
      expect(exitCode, ExitCode.usage.code);
      verify(
        () => logger.err(any(that: contains('Could not resolve Flutter SDK'))),
      ).called(1);
      verifyNever(
        () => logger.err(CodePushPatchSubCommand.baselineUnsupportedMessage),
      );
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
  });

  group('--baseline without --build', () {
    late File patch;
    final patchBytes = List<int>.generate(64, (i) => i);

    setUp(() {
      patch = File('${scratch.path}/update.bin')..writeAsBytesSync(patchBytes);
    });

    test(
        'is ignored with an advisory, and the patch file is uploaded '
        'unchanged', () async {
      final exitCode = await runPatch([
        '--release-id',
        'rel-1',
        '--unsigned',
        '--patch-file',
        patch.path,
        '--baseline',
        baseline.path,
      ]);

      verify(
        () => logger.warn(CodePushPatchSubCommand.baselineIgnoredWarning),
      ).called(1);
      verifyNever(
        () => logger.err(CodePushPatchSubCommand.baselineUnsupportedMessage),
      );
      // The run went ahead to the upload; the stub server's 401 is how
      // it ends.
      expect(exitCode, ExitCode.software.code);
      final uploads = [
        for (final r in seen)
          if (r.method == 'POST' && r.path == '/api/v1/patches') r,
      ];
      expect(uploads, hasLength(1));
      expect(gzip.decode(uploads.single.body), patchBytes);
      // No build service work: no diff, no rebuild, no re-packaging.
      verifyZeroInteractions(buildService);
    });

    test('an empty value is still rejected, before any request', () async {
      final exitCode = await runPatch([
        '--release-id',
        'rel-1',
        '--unsigned',
        '--patch-file',
        patch.path,
        '--baseline',
        '',
      ]);

      expect(exitCode, ExitCode.usage.code);
      verify(
        () => logger.err(any(that: contains('Empty --baseline'))),
      ).called(1);
      verifyZeroInteractions(buildService);
      expect(requests(), isEmpty);
    });
  });
}
