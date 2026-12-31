import 'dart:io';

import 'package:flutter_compile/src/commands/codepush_commands/_codepush_shared_args.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/functions.dart';
import 'package:test/test.dart';

import '../../../helpers/temp_home.dart';

/// Advice that sends someone to `fcp codepush status` has to name an
/// app: `status` stops without one. It names the app `status` itself
/// would pick — the project's own file first, then the machine-wide
/// setting — and says what to fill in where neither records one.
void main() {
  final tempHome = TempHome();
  late Directory project;
  late Directory elsewhere;

  setUp(() {
    tempHome.setUp();
    project = Directory.systemTemp.createTempSync('advice_project_');
    File('${project.path}/pubspec.yaml').writeAsStringSync('name: demo\n');
    elsewhere = Directory.systemTemp.createTempSync('advice_elsewhere_');
  });

  tearDown(() {
    project.deleteSync(recursive: true);
    elsewhere.deleteSync(recursive: true);
    tempHome.tearDown();
  });

  void recordInProject(String appId) =>
      File('${project.path}/${CodePushClient.rcFileName}')
          .writeAsStringSync('codepush_app_id:$appId\n');

  Future<void> recordForThisMachine(String appId) => F.writeKeyValueToRcConfig(
        File('${F.homeDir()}/${CodePushClient.rcFileName}'),
        'codepush_app_id',
        appId,
      );

  test("the project's app id comes first", () async {
    recordInProject('app-of-this-project');
    await recordForThisMachine('app-of-this-machine');

    expect(
      await statusCommandAdvice(projectDir: project),
      'fcp codepush status --app-id app-of-this-project',
    );
  });

  test('a directory inside the project names the same app', () async {
    recordInProject('app-of-this-project');
    final inside = Directory('${project.path}/lib/src')
      ..createSync(recursive: true);

    expect(
      await statusCommandAdvice(projectDir: inside),
      'fcp codepush status --app-id app-of-this-project',
    );
  });

  test('the machine-wide app id where the project records none', () async {
    await recordForThisMachine('app-of-this-machine');

    expect(
      await statusCommandAdvice(projectDir: project),
      'fcp codepush status --app-id app-of-this-machine',
    );
  });

  test('the machine-wide app id outside any project', () async {
    await recordForThisMachine('app-of-this-machine');

    expect(
      await statusCommandAdvice(projectDir: elsewhere),
      'fcp codepush status --app-id app-of-this-machine',
    );
  });

  test('a placeholder where no app id is recorded', () async {
    // A saved login does not make an app id.
    await CodePushClient.storeToken('saved-login-marker');

    for (final directory in [project, elsewhere]) {
      expect(
        await statusCommandAdvice(projectDir: directory),
        'fcp codepush status --app-id <your app id>',
      );
    }
  });

  test('a blank app id counts as none', () async {
    recordInProject('   ');

    expect(
      await statusCommandAdvice(projectDir: project),
      'fcp codepush status --app-id <your app id>',
    );
  });
}
