import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_build_service.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/codepush_connection_failure.dart';
import 'package:flutter_compile/src/shared/codepush_server_url.dart';
import 'package:flutter_compile/src/shared/constants.dart';
import 'package:flutter_compile/src/shared/functions.dart';
import 'package:mason_logger/mason_logger.dart';

/// Ensures `<uses-permission android:name="android.permission.INTERNET"/>` is
/// declared in the (release) manifest. Returns the manifest unchanged if the
/// permission is already present, otherwise inserts it right after the opening
/// `<manifest ...>` tag. `flutter create` declares INTERNET only in the
/// debug/profile manifests, so a release build otherwise cannot reach the
/// update server and code push fails at runtime with a SocketException.
String ensureInternetPermission(String manifest) {
  // Ignore XML comments when checking, so a commented-out permission
  // (e.g. a scaffold's "uncomment for release" hint) still gets a real
  // declaration inserted.
  final uncommented = manifest.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
  if (uncommented.contains('android.permission.INTERNET')) {
    return manifest;
  }
  final match = RegExp(r'<manifest\b[^>]*>').firstMatch(manifest);
  if (match == null) {
    return manifest;
  }
  const permission =
      '\n    <uses-permission android:name="android.permission.INTERNET"/>';
  return manifest.substring(0, match.end) +
      permission +
      manifest.substring(match.end);
}

/// Computes the manifest content `fcp codepush init` should write, or null
/// when no write is needed. This is the write decision for all three manifest
/// states, kept pure so each branch is directly testable:
///
/// - fresh scaffold (`${applicationName}` placeholder): the INTERNET
///   permission is ensured and the placeholder is pointed at `.CodePushApp`;
/// - custom Application class (no placeholder, no `CodePushApp`): only the
///   INTERNET permission is ensured — the Application class stays untouched
///   (the caller warns with wiring instructions);
/// - re-run (`CodePushApp` already wired): only a missing INTERNET
///   permission triggers a write, so repeat runs are no-ops.
String? computeManifestUpdate(String manifestContent) {
  final updated = ensureInternetPermission(manifestContent);
  if (updated.contains('android:name="\${applicationName}"')) {
    return updated.replaceFirst(
      'android:name="\${applicationName}"',
      'android:name=".CodePushApp"',
    );
  }
  return updated == manifestContent ? null : updated;
}

/// A bare drive designator, e.g. `C:` — the only non-empty segment a
/// Windows drive-root URI has.
final RegExp _kDriveDesignator = RegExp(r'^[A-Za-z]:$');

/// The app name to fall back on when `pubspec.yaml` names none: the
/// last segment of the current directory's URI.
///
/// Via the URI rather than splitting on '/': a Windows path is
/// separated by '\', so the split returned the whole path as the app
/// name. A directory URI ends in a separator, so the trailing empty
/// segment is dropped.
///
/// The drive root needs its own case. `Directory('C:\\').uri` is
/// `file:///C:/`, whose only non-empty segment is `C:` — a drive
/// letter, not a name. POSIX's `/` has no non-empty segments at all and
/// already fell back to `app`; Windows should reach the same place.
String defaultAppNameFrom(Uri directory) {
  final segments =
      directory.pathSegments.where((segment) => segment.isNotEmpty).toList();
  if (segments.isEmpty) return 'app';
  final last = segments.last;
  if (segments.length == 1 && _kDriveDesignator.hasMatch(last)) return 'app';
  return last;
}

/// The `android:name` attribute of the `<application ...>` element, or null.
/// Scoped to the application tag so permission declarations above it can't
/// be mistaken for the Application class name.
String? findApplicationClassName(String manifestContent) {
  final applicationTag =
      RegExp(r'<application\b[^>]*>').firstMatch(manifestContent)?.group(0);
  if (applicationTag == null) return null;
  return RegExp(r'android:name="([^"]+)"').firstMatch(applicationTag)?.group(1);
}

/// The asset-copy body of the generated `CodePushApp.onCreate()`. The
/// copy must run on every launch: the asset is the source of truth and
/// changes with each app update, while a copy guarded by `exists()`
/// would stay frozen at whatever the first install shipped.
const String kCodePushAppCopyBlock = '''
        try {
            val dest = File(filesDir, "codepush.yaml")
            assets.open("codepush.yaml").use { input ->
                dest.outputStream().use { output -> input.copyTo(output) }
            }
        } catch (e: Exception) {
            android.util.Log.e("CodePushApp", "Failed to copy codepush.yaml", e)
        }''';

/// The exists-guarded copy body a pre-0.19 CLI generated.
const String _kLegacyCodePushAppCopyBlock = '''
        try {
            val dest = File(filesDir, "codepush.yaml")
            if (!dest.exists()) {
                assets.open("codepush.yaml").use { input ->
                    dest.outputStream().use { output -> input.copyTo(output) }
                }
            }
        } catch (_: Exception) {}''';

/// The v1-embedding import and superclass earlier CLI versions
/// scaffolded, and the plain-`Application` pair that replaces them.
///
/// `io.flutter.app.FlutterApplication` is a `@Deprecated` subclass of
/// `android.app.Application`, kept only so v1-embedding projects still
/// compile; its own doc tells a project that needs to extend
/// `Application` to extend `android.app.Application` instead. It is
/// near-empty rather than literally empty: it carries
/// `getCurrentActivity()` / `setCurrentActivity()`, so a v1-era plugin
/// that casts `getApplicationContext()` to it would throw
/// `ClassCastException` once this migration runs. Such a plugin cannot
/// work on a modern Flutter anyway, which is why the swap is still
/// right — but the claim is "near-empty", not "empty".
/// Extending it buys nothing, warns in a file the app author did not
/// write, and makes every scaffolded project a removal candidate's
/// hostage. `filesDir`, `assets` and the pre-`super.onCreate()` ordering
/// are all `Application` members, so the swap changes no behavior — and
/// it makes the scaffold match what the manifest's default
/// `applicationName` already resolves to.
const String _kLegacyEmbeddingImport =
    'import io.flutter.app.FlutterApplication';
const String kCodePushAppImport = 'import android.app.Application';
const String _kLegacyEmbeddingSuperclass =
    'class CodePushApp : FlutterApplication()';
const String kCodePushAppSuperclass = 'class CodePushApp : Application()';

/// The `CodePushApp.kt` source `fcp codepush init` scaffolds for
/// [packageName]. Pure so the generated shape — which the docs mirror
/// as the manual recovery path — is pinned by tests rather than by
/// reading a string literal buried in a file-writing branch.
String codePushAppKotlinSource(String packageName) => '''
package $packageName

$kCodePushAppImport
import java.io.File

$kCodePushAppSuperclass {
    override fun onCreate() {
        // Copy codepush.yaml from assets to files dir before Flutter engine init.
$kCodePushAppCopyBlock
        super.onCreate()
    }
}
''';

/// [source] with CRLF line endings collapsed to LF.
///
/// Every gate below matches text joined with `\n`, but `CodePushApp.kt`
/// is a COMMITTED source file and Git for Windows defaults to
/// `core.autocrlf=true` — so a re-run of `init` on a Windows checkout
/// reads it back as CRLF. Without normalizing, the single-line
/// embedding gates still matched while the multi-line copy gate never
/// did: the file was rewritten, the user was told "Updated", and the
/// frozen-config bug the copy migration exists to fix survived. The
/// current file fared no better — it warned "has been modified" on
/// every run, for a file nobody had touched.
String _lf(String source) => source.replaceAll('\r\n', '\n');

/// Whether two filesystem paths name the same file, for the one decision
/// that compares a path READ BACK from `~/.flutter_compilerc` against one
/// this process composed. Windows accepts either separator and matches
/// case-insensitively, so a rc entry written as `C:\tmp\...` must still
/// equal a composed `C:/tmp/...`; POSIX is exact, where case and a
/// literal backslash are both significant in a filename.
bool _samePath(String a, String b) => Platform.isWindows
    ? a.replaceAll(r'\', '/').toLowerCase() ==
        b.replaceAll(r'\', '/').toLowerCase()
    : a == b;

/// After a keypair has been copied out of the legacy directory, whether
/// `codepush_signing_key` in `~/.flutter_compilerc` should be repointed
/// at the new copy.
///
/// Yes when the entry is absent or blank (nothing to preserve) or still
/// names [legacyKeyPath], the original that was just copied — leaving it
/// there would break the next `fcp codepush patch` the moment the user
/// takes this command's advice and deletes the old directory.
///
/// **No for any other value.** A path the user chose (`keys generate
/// --output-dir &lt;custom&gt;`) is an explicit statement about which key the
/// server verifies against; overwriting it would start signing with a key
/// the server has never seen, which is the failure the migration exists
/// to prevent — so an unrecognized entry is left exactly as it is.
bool shouldRepointStoredSigningKey({
  required String? storedKeyPath,
  required String legacyKeyPath,
}) {
  final stored = storedKeyPath?.trim();
  if (stored == null || stored.isEmpty) return true;
  return _samePath(stored, legacyKeyPath);
}

/// The exists-guarded copy body still needs a human: it is neither what
/// this CLI generates nor a shape the migration recognizes, so `init`
/// left it as it is.
const String kCodePushAppCopyFixWarning =
    'CodePushApp.kt keeps a copy of codepush.yaml that this CLI did not '
    'generate (the file has been modified), so it was left as it is. '
    'Make sure that copy runs on every launch — remove any exists-check '
    'around it, or the app keeps serving whatever config its first '
    'install shipped.';

/// The file still names the deprecated v1-embedding base class, in a
/// shape the migration deliberately refuses to rewrite.
const String kCodePushAppLegacyEmbeddingWarning =
    'CodePushApp.kt still references the deprecated '
    'io.flutter.app.FlutterApplication, in a shape this CLI did not '
    'generate — it was left as it is. Change it by hand to '
    '"$kCodePushAppImport" and "$kCodePushAppSuperclass".';

/// Whether [source] lacks the generated asset-copy body, so the copy
/// migration could not be applied and a human still has to fix it.
bool codePushAppNeedsCopyFix(String source) =>
    !_lf(source).contains(kCodePushAppCopyBlock);

/// Whether [source] still references the deprecated v1-embedding base
/// class. True only for a half-matching pair the rewrite leaves alone
/// (a renamed class, or the import without the superclass): leaving
/// such a file untouched is right, saying nothing about it is not.
bool codePushAppUsesLegacyEmbedding(String source) {
  final normalized = _lf(source);
  return normalized.contains(_kLegacyEmbeddingImport) ||
      normalized.contains(_kLegacyEmbeddingSuperclass);
}

/// The rewrite `init` applies to an EXISTING `CodePushApp.kt`, with one
/// note per migration applied — or null when the file needs no change.
///
/// Two independent migrations, both keyed on the EXACT text an earlier
/// CLI generated, so a file the app author has since edited is left
/// alone (the caller warns instead):
///
///  * the exists-guarded copy body → the copy-every-launch body;
///  * the deprecated v1-embedding base class → `android.app.Application`.
///
/// The embedding swap requires BOTH the import and the superclass line
/// to match: rewriting the import alone would leave a dangling
/// `FlutterApplication` reference in a file we no longer understand.
///
/// Matching is line-ending agnostic (see [_lf]); the result is handed
/// back in the endings the input carried, so a Windows checkout is not
/// silently converted to LF by an upgrade run.
({String source, List<String> notes})? upgradeCodePushAppSource(
  String existing,
) {
  final wasCrlf = existing.contains('\r\n');
  var source = _lf(existing);
  final notes = <String>[];
  if (source.contains(_kLegacyCodePushAppCopyBlock)) {
    source = source.replaceFirst(
      _kLegacyCodePushAppCopyBlock,
      kCodePushAppCopyBlock,
    );
    notes.add('Updated: CodePushApp.kt (config now refreshes on every launch)');
  }
  if (source.contains(_kLegacyEmbeddingImport) &&
      source.contains(_kLegacyEmbeddingSuperclass)) {
    source = source
        .replaceFirst(_kLegacyEmbeddingImport, kCodePushAppImport)
        .replaceFirst(_kLegacyEmbeddingSuperclass, kCodePushAppSuperclass);
    notes.add(
      'Updated: CodePushApp.kt (extends android.app.Application; the '
      'previous base class is deprecated)',
    );
  }
  if (notes.isEmpty) return null;
  return (
    source: wasCrlf ? source.replaceAll('\n', '\r\n') : source,
    notes: notes,
  );
}

/// Everything `init` should do about an EXISTING `CodePushApp.kt`.
///
/// Pure so the DISPATCH is pinned by tests, not just the rewrite. The
/// rewrite and the warnings answer independent questions, and chaining
/// them (`if (upgraded != null) … else if (needs a fix) warn`) is what
/// let an embedding-only rewrite report "Updated" while silently
/// swallowing the warning that a hand-edited copy body was still
/// freezing the app's config. Warnings are therefore computed from the
/// POST-upgrade source, whether or not anything was upgraded.
({String? source, List<String> notes, List<String> warnings, String summary})
    reconcileCodePushAppSource(String existing) {
  final upgraded = upgradeCodePushAppSource(existing);
  final effective = upgraded?.source ?? existing;
  final warnings = <String>[
    if (codePushAppNeedsCopyFix(effective)) kCodePushAppCopyFixWarning,
    if (codePushAppUsesLegacyEmbedding(effective))
      kCodePushAppLegacyEmbeddingWarning,
  ];
  // The summary must answer to the WARNINGS, not just to whether a
  // rewrite happened. They key on different questions — "did anything
  // change" vs "does a human still have to touch this" — and every
  // case where a warning fires without a rewrite produced the pair
  // "CodePushApp.kt: already configured" under "✓ Android configured",
  // printed after a warning saying the CLI could not fix the file. The
  // summary is the last line the user reads about it, so it is the one
  // that has to carry the doubt.
  final String summary;
  if (warnings.isNotEmpty) {
    summary = upgraded != null
        ? 'Updated: CodePushApp.kt (still needs a manual fix — see the '
            'warning above)'
        : 'CodePushApp.kt: needs a manual fix — see the warning above';
  } else {
    summary = upgraded != null
        ? 'Updated: CodePushApp.kt'
        : 'CodePushApp.kt: already configured';
  }
  return (
    source: upgraded?.source,
    notes: upgraded?.notes ?? const <String>[],
    warnings: warnings,
    summary: summary,
  );
}

String? machineAppIdAdvisory({
  required String? machineAppId,
  required String newAppId,
  required String appIdPath,
}) {
  final previous = machineAppId?.trim() ?? '';
  final current = newAppId.trim();
  if (previous.isEmpty) return null;
  if (previous == current) return null;
  final machineRc = '${F.homeDir()}/${CodePushClient.rcFileName}';
  final pinned = appIdPath != machineRc
      ? 'This project is pinned to $current by $appIdPath, so a later '
          '"fcp codepush init" elsewhere cannot move it. '
      : '';
  return '${pinned}The machine-wide fallback in '
      '~/${CodePushClient.rcFileName} was repointed from $previous to '
      '$current. Any OTHER project on this machine without its own '
      '${CodePushClient.rcFileName} now resolves $current instead of '
      '$previous — run "fcp codepush init --app-id $previous" there to '
      'pin it (records the id; creates nothing), or pass --app-id '
      "$previous to that project's codepush commands. Do NOT run a "
      'bare "fcp codepush init" there: that creates a NEW app.';
}

/// The message `init` prints when the server has ALREADY created the
/// app but recording its id locally failed.
///
/// Pure and public for the same reason [machineAppIdAdvisory] is: this
/// is a recovery instruction handed to an operator who is one wrong
/// move — running `init` again — away from a duplicate app, and an
/// instruction that names a directory and a command writing DIFFERENT
/// files is worse than no instruction at all.
///
/// **`fcp config set` is deliberately not offered.** It writes
/// [machineRcPath], which [rcTarget] shadows ([CodePushClient.getAppId]
/// reads the project file first). In the case that actually happens —
/// a stale, read-only project `.flutter_compilerc` — it reports success
/// while every later `release`/`patch` keeps uploading to the OLD app.
/// The two instructions that always work are writing the key into
/// [rcTarget] and passing `--app-id`, so those are the two given.
///
/// [projectFileRecorded] separates the two failures
/// [CodePushClient.storeAppId] can have: it writes the project file
/// first and mirrors into the machine-wide file second, so a throw does
/// not mean nothing landed. Telling an operator their project file is
/// unwritten when it is correct sends them to fix what is not broken.
/// `init --app-id`: records an existing app id without creating
/// anything. Public for direct testing.
Future<int> runPinExistingApp({
  required String appId,
  required Logger logger,
}) async {
  final machineAppId = await CodePushClient.getMachineAppId();
  final machineRcPath = '${F.homeDir()}/${CodePushClient.rcFileName}';
  final rcTarget = CodePushClient.projectRcFile()?.path ?? machineRcPath;
  final String appIdPath;
  try {
    appIdPath = await CodePushClient.storeAppId(appId);
  } catch (e) {
    logger.err(appIdRecordFailureMessage(
      appId: appId,
      rcTarget: rcTarget,
      machineRcPath: machineRcPath,
      error: e,
      created: false,
      // Contents, not existence: the likeliest pin failure is a
      // read-only project file carrying the OLD id — existsSync would
      // claim the pin took while every upload keeps going to the old
      // app (round 4, the round-2 false-reassurance at a new site).
      projectFileRecorded: await _rcFileCarriesAppId(rcTarget, appId),
    ));
    return ExitCode.software.code;
  }
  logger.success('Pinned app $appId in $appIdPath (no app was created).');
  // storeAppId also mirrors into the machine-wide fallback. When a
  // previous value was repointed, machineAppIdAdvisory (below) says so
  // loudly; when there was NOTHING there before, the advisory is
  // rightly silent — but the second write still happened, and the full
  // init path names it, so pin mode does too (round 5).
  if ((machineAppId ?? '').trim().isEmpty && appIdPath != machineRcPath) {
    logger.info('Also mirrored to: $machineRcPath (the fallback for '
        'tools that resolve without a project directory).');
  }
  final advisory = machineAppIdAdvisory(
    machineAppId: machineAppId,
    newAppId: appId,
    appIdPath: appIdPath,
  );
  if (advisory != null) logger.warn(advisory);
  return ExitCode.success.code;
}

String appIdRecordFailureMessage({
  required String appId,
  required String rcTarget,
  required String machineRcPath,
  required bool projectFileRecorded,
  required Object error,
  bool created = true,
}) {
  const key = Constants.codePushAppIdKey;
  // Pin mode (`init --app-id`) is local-only and idempotent: nothing
  // was created, and re-running it after fixing the obstacle IS the
  // recovery — the post-201 warning would forbid the safe command
  // (round 4).
  final doNotReRun = created
      ? 'Do NOT re-run "fcp codepush init" — that would '
          'create a SECOND app.'
      : 'Once the obstacle is fixed, re-running '
          '"fcp codepush init --app-id $appId" is safe — it is '
          'local-only and idempotent.';
  final lede = created ? 'App $appId was created' : 'Nothing was created';

  if (projectFileRecorded) {
    return '$lede — the id WAS recorded in '
        '$rcTarget, but the machine-wide fallback in $machineRcPath '
        'could not be updated: $error\n'
        '$doNotReRun This project already resolves $appId; only tools '
        'that resolve without a project directory (the IDE extensions) '
        'keep reading the older fallback. Add "$key: $appId" to '
        '$machineRcPath to move those too.';
  }

  // Only worth saying when the two paths really are different files;
  // outside a project root `storeAppId` targets the machine-wide file
  // itself and there is nothing to shadow.
  final shadowNote = rcTarget != machineRcPath
      ? ' "fcp config set" is not a substitute — it writes '
          '$machineRcPath, which $rcTarget takes precedence over.'
      : '';

  return '$lede — the app id $appId could not be recorded in '
      '$rcTarget: $error\n'
      '$doNotReRun Record it by adding this line to $rcTarget:\n'
      '    $key: $appId\n'
      'or by passing --app-id $appId to the codepush commands.'
      '$shadowNote';
}

/// Whether the rc file at [rcPath] already carries [appId].
///
/// Never throws: this runs inside a failure path, where a second
/// exception would replace an actionable message with a stack trace.
/// Unreadable reads as "not recorded" — the conservative answer, since
/// it produces the instructions that fix an unwritten file.
Future<bool> _rcFileCarriesAppId(String rcPath, String appId) async {
  try {
    final value = await F.readValueForKeyFromRcConfig(
      File(rcPath),
      Constants.codePushAppIdKey,
    );
    return value != null && value.trim() == appId;
  } catch (_) {
    return false;
  }
}

class CodePushInitSubCommand extends Command<int> {
  CodePushInitSubCommand(this._logger) {
    argParser
      ..addOption(
        'name',
        help: 'App name (defaults to pubspec name or directory name).',
      )
      ..addOption(
        'platform',
        help: 'Target platform (android, ios).',
      )
      ..addOption(
        'app-id',
        help: 'Pin this project to an EXISTING app id instead of creating '
            'a new app. Records the id locally (the project file when run '
            'inside a project); makes no server call, uploads no key, and '
            'scaffolds nothing.',
      );
  }

  final Logger _logger;

  @override
  final String name = 'init';
  @override
  final String description =
      'Initialize code push for this project (creates an app on the server).';

  @override
  Future<int> run() async {
    final pinAppId = (argResults?['app-id'] as String?)?.trim();
    if (pinAppId != null && pinAppId.isNotEmpty) {
      // Pin-only mode: record an EXISTING app id. Local-only by
      // design — no login, no server call, no key upload, no
      // scaffold — because the population running this is a project
      // that already has a live app (a fresh clone, or a project the
      // machine-wide repoint stranded), and every server-touching
      // step of a full init is a way to damage it.
      return runPinExistingApp(appId: pinAppId, logger: _logger);
    }
    final token = await CodePushClient.getStoredToken();
    if (token == null || token.isEmpty) {
      _logger.err('Not logged in. Run "fcp codepush login" first.');
      return ExitCode.software.code;
    }

    // Determine app name.
    var appName = argResults?['name'] as String?;
    if (appName == null || appName.isEmpty) {
      final pubspec = File('pubspec.yaml');
      if (pubspec.existsSync()) {
        final content = pubspec.readAsStringSync();
        final match =
            RegExp(r'^name:\s*(.+)$', multiLine: true).firstMatch(content);
        if (match != null) appName = match.group(1)?.trim();
      }
      appName ??= defaultAppNameFrom(Directory.current.uri);
    }

    final platform = argResults?['platform'] as String?;
    final serverUrl = await CodePushClient.getServerUrl();

    // Generate the keypair BEFORE the app-create call so the public key
    // rides the same POST and signature verification is on from the
    // first patch. If key gen fails (openssl missing), we still create
    // the app — it'll be grandfathered and the user can run
    // `fcp codepush keys register` later.
    // The keypair location comes from CodePushClient so `init`, `keys
    // generate` and `keys register` cannot name different directories
    // — which is exactly what happened when only `init` moved to
    // F.homeDir() (USERPROFILE on Windows) and `keys` stayed on $HOME.
    //
    // Migrate BEFORE the exists-check. Without this an upgrading
    // Windows user's key at C:\tmp\.flutter_codepush is invisible to a
    // check against %USERPROFILE%, so a brand-new keypair is generated
    // and `storeSigningKey` repoints the rc file at it — every later
    // patch signed with a key the server has never seen, for apps whose
    // builds are already in the field.
    final migration = CodePushClient.migrateLegacySigningKey();
    switch (migration.outcome) {
      case SigningKeyMigrationOutcome.migrated:
        // Copying the key is only half the migration. `fcp codepush
        // patch` signs with whatever `codepush_signing_key` in
        // ~/.flutter_compilerc names, and that entry was written by the
        // release that put the key in the OLD directory — so it still
        // points there. Left alone, this command would hand out advice
        // ("delete the old copy") that breaks the very next patch with
        // "Stored signing key not found". Repoint the entry at the copy
        // that is authoritative from here on.
        //
        // Only when the entry is unset or still names the original we
        // just copied, though. A user who ran `keys generate
        // --output-dir <custom>` pointed the rc somewhere deliberately,
        // and silently re-keying them to the canonical copy would sign
        // future patches with a key the server has never verified —
        // precisely the failure this migration exists to prevent.
        final migratedKeyPath =
            '${migration.toDir}/${CodePushClient.signingPrivateKeyName}';
        final legacyKeyPath =
            '${migration.fromDir}/${CodePushClient.signingPrivateKeyName}';
        final storedKeyPath =
            (await CodePushClient.getStoredSigningKey())?.trim();
        final repointed = shouldRepointStoredSigningKey(
          storedKeyPath: storedKeyPath,
          legacyKeyPath: legacyKeyPath,
        );
        final String storedKeyNote;
        if (repointed) {
          await CodePushClient.storeSigningKey(migratedKeyPath);
          storedKeyNote = '~/.flutter_compilerc now names the new copy, so '
              'the old one is safe to delete once you have confirmed a '
              'patch still uploads.';
        } else {
          storedKeyNote = '~/.flutter_compilerc names "$storedKeyPath" and '
              'was left alone — that key is what signs your patches, so '
              'keep it where it is.';
        }
        _logger.info(
          'Moved your signing keypair from ${migration.fromDir} to '
          '${migration.toDir}. Earlier releases wrote it to the first '
          'path; every command reads the second now. $storedKeyNote',
        );
      case SigningKeyMigrationOutcome.failed:
        // Do NOT generate over this. Keep using the key the server
        // already knows, wherever it is.
        _logger.warn(
          'Your signing keypair is at ${migration.fromDir} and could '
          'not be copied to ${migration.toDir}: ${migration.error}\n'
          'It will keep being used from where it is, so nothing is '
          're-keyed — but copy the directory across when you can, '
          'since that is where the other commands look.',
        );
      case SigningKeyMigrationOutcome.nothingToDo:
        break;
    }

    final keyDir = CodePushClient.resolveSigningKeyDir();
    final privateKeyPath = '$keyDir/${CodePushClient.signingPrivateKeyName}';
    final publicKeyPath = '$keyDir/${CodePushClient.signingPublicKeyName}';
    var keysGeneratedThisRun = false;
    if (!File(privateKeyPath).existsSync()) {
      final keyProgress = _logger.progress('Generating RSA signing key pair');
      final buildService = CodePushBuildService(logger: _logger);
      // Process.runSync throws (rather than exiting nonzero) when the
      // openssl executable is missing entirely — and this block now runs
      // outside the command's main try/catch, so degrade in place.
      (String, String)? keyResult;
      Object? keyError;
      try {
        keyResult = await buildService.generateSigningKey(keyDir);
      } catch (e) {
        keyResult = null;
        keyError = e;
      }
      if (keyResult != null) {
        await CodePushClient.storeSigningKey(keyResult.$1);
        keyProgress.complete('Signing keys generated');
        _logger.info('  Private key: ${keyResult.$1}');
        _logger.info('  Public key:  ${keyResult.$2}');
        keysGeneratedThisRun = true;
      } else {
        keyProgress.fail('Could not generate signing keys');
        // Naming the directory and the actual error matters: with no
        // HOME/USERPROFILE the path resolves to `/.flutter_codepush`,
        // the create throws, and "openssl missing?" sends the user to
        // debug a tool that is working fine.
        if (F.homeDir().isEmpty) {
          _logger.warn(
            'Neither HOME nor USERPROFILE is set, so the key directory '
            'resolved to "$keyDir", which is not writable. Set one of '
            'them, or run `fcp codepush keys generate --output-dir '
            '<path>`.',
          );
        } else if (keyError != null) {
          _logger.warn('Writing the keypair to $keyDir failed: $keyError');
        } else {
          _logger.warn('Is openssl installed and on PATH?');
        }
        _logger.warn(
          'Patches will not be signed. Once that is fixed, run '
          '`fcp codepush keys generate` and `fcp codepush keys register`.',
        );
      }
    }
    String? publicKeyPemForCreate;
    // The key uploaded with the create POST must be the one that pairs
    // with what actually SIGNS patches (the rc entry when it names a
    // live key) - not blindly the directory this run generated into
    // (round 4).
    final activePublicKeyPath =
        await CodePushClient.resolveActivePublicKeyPath();
    if (File(activePublicKeyPath).existsSync()) {
      publicKeyPemForCreate =
          File(activePublicKeyPath).readAsStringSync().trim();
    } else if (File(publicKeyPath).existsSync()) {
      publicKeyPemForCreate = File(publicKeyPath).readAsStringSync().trim();
    }

    final progress = _logger.progress('Creating app "$appName"');

    // Set the moment the server answers 201. Everything after that
    // point — recording the id, scaffolding — can still fail, and when
    // it does the operator must NOT be told app creation failed: they
    // would re-run `init` and create a second app.
    String? createdAppId;
    // The spinner must end exactly once, and — once the app exists —
    // never as a failure.
    var progressResolved = false;

    final httpClient = CodePushClient.newHttpClient();
    try {
      final uri = serverEndpoint(serverUrl, '/api/v1/apps');
      final request = await whileConnecting(() => httpClient.postUrl(uri));
      request.headers.set('Authorization', 'Bearer $token');
      request.headers.set('Content-Type', 'application/json');
      request.headers.set('Accept', 'application/json');
      request.write(json.encode({
        'name': appName,
        if (platform != null) 'platform': platform,
        if (publicKeyPemForCreate != null) 'public_key': publicKeyPemForCreate,
      }));

      final response = await onceSent(request.close);
      final body =
          await onceSent(() => response.transform(utf8.decoder).join());
      final result = json.decode(body) as Map<String, dynamic>;
      final statusCode = response.statusCode;

      if (statusCode == 401) {
        progress.fail('Session expired. Run "fcp codepush login" again.');
        return ExitCode.software.code;
      }

      if (statusCode != 201) {
        progress.fail('Error: ${result['error'] ?? 'Unknown'}');
        return ExitCode.software.code;
      }

      final app = result['app'] as Map<String, dynamic>?;
      final appId = app?['id'] as String? ?? '';
      createdAppId = appId;

      // Read the machine-wide id BEFORE storing, so the advisory below
      // compares against what this machine resolved a moment ago.
      final machineAppId = await CodePushClient.getMachineAppId();
      final machineRcPath = '${F.homeDir()}/${CodePushClient.rcFileName}';
      final rcTarget = CodePushClient.projectRcFile()?.path ?? machineRcPath;

      final String appIdPath;
      try {
        appIdPath = await CodePushClient.storeAppId(appId);
      } catch (e) {
        // The app EXISTS server-side from here on. Failing the spinner
        // would send an operator back to `init` for a DUPLICATE app;
        // only a local write went wrong, so say that and hand the id
        // back.
        progressResolved = true;
        progress.complete('App created');
        _logger.err(
          appIdRecordFailureMessage(
            appId: appId,
            rcTarget: rcTarget,
            machineRcPath: machineRcPath,
            projectFileRecorded: await _rcFileCarriesAppId(rcTarget, appId),
            error: e,
          ),
        );
        return ExitCode.software.code;
      }

      progressResolved = true;
      progress.complete('App created');
      _logger.info('  App ID: $appId');
      _logger.info('  Name:   $appName');

      if (keysGeneratedThisRun) {
        _logger.info(
          '  Public key was registered with this app — signature '
          'verification is enabled from your first patch.',
        );
      } else if (File(privateKeyPath).existsSync()) {
        _logger.info('  Signing key: $privateKeyPath (existing)');
        if (publicKeyPemForCreate != null) {
          _logger.info(
            '  Public key was uploaded with this app, signature '
            'verification is enabled.',
          );
        }
      }

      _logger.info('  App id recorded in: $appIdPath');
      if (rcTarget != machineRcPath) {
        _logger.info(
          '    That file holds only this project\'s app id — no '
          'credentials — so it is safe to commit and share with your '
          'team.',
        );
        // storeAppId writes a SECOND file. Naming it here is the
        // difference between an operator who knows where the fallback
        // lives and one surprised by the advisory below.
        _logger.info(
          '  Also mirrored to: $machineRcPath (the fallback for tools '
          'that resolve without a project directory)',
        );
      }
      final staleMachineIdWarning = machineAppIdAdvisory(
        machineAppId: machineAppId,
        newAppId: appId,
        appIdPath: appIdPath,
      );
      if (staleMachineIdWarning != null) {
        _logger.warn(staleMachineIdWarning);
      }

      // ── Native setup ──────────────────────────────────────────
      final version = _readPubspecVersion() ?? '1.0.0+1';
      _logger.info('');
      _setupAndroid(
        appId,
        version,
        storedSigningKeyPath: await CodePushClient.getStoredSigningKey(),
      );
      await _setupIos(version);
      _setupPubspec();
      _logger.info('');
      _logger.success('Code push initialized! Next steps:');
      _logger.info('  1. Wrap your app with CodePushOverlay in main.dart:');
      _logger.info('');
      _logger.info(
          '     import \'package:flutterplaza_code_push/flutterplaza_code_push.dart\';');
      _logger.info('');
      _logger.info('     runApp(');
      _logger.info('       CodePushOverlay(');
      _logger.info('         config: CodePushConfig(');
      _logger.info("           serverUrl: '$serverUrl',");
      _logger.info("           appId: '$appId',");
      _logger.info("           releaseVersion: '$version',");
      _logger.info('         ),');
      _logger.info('         child: MyApp(),');
      _logger.info('       ),');
      _logger.info('     );');
      _logger.info('');
      _logger.info('  2. Run: fcp codepush release --build');
      _logger.info('');
      _logger.info(
        '  If any automated step failed, do it manually:\n'
        '\n'
        '  ANDROID:\n'
        '    a. Create android/app/src/main/assets/codepush.yaml:\n'
        '         enabled: true\n'
        '         release_version: "$version"\n'
        '\n'
        // Interpolated, not retyped: this block is what a customer
        // reads when the automated step did not finish, i.e. exactly
        // when the generated file is missing. The two must never
        // describe different base classes.
        '    b. Create CodePushApp.kt next to MainActivity.kt:\n'
        '         package <your.package>\n'
        '         $kCodePushAppImport\n'
        '         import java.io.File\n'
        '         $kCodePushAppSuperclass {\n'
        '           override fun onCreate() {\n'
        '             try {\n'
        '               val dest = File(filesDir, "codepush.yaml")\n'
        '               assets.open("codepush.yaml").use { i ->\n'
        '                 dest.outputStream().use { o -> i.copyTo(o) }\n'
        '               }\n'
        '             } catch (e: Exception) {\n'
        '               android.util.Log.e("CodePushApp", "copy failed", e)\n'
        '             }\n'
        '             super.onCreate()\n'
        '           }\n'
        '         }\n'
        '\n'
        '    c. In AndroidManifest.xml:\n'
        '       - If using default: change android:name="\${applicationName}"\n'
        '         to android:name=".CodePushApp"\n'
        '       - If using flavors or custom Application class: add the\n'
        '         codepush.yaml copy logic to your existing Application.onCreate()\n'
        '         BEFORE super.onCreate()\n'
        '\n'
        '  iOS:\n'
        '    a. In ios/Runner/Info.plist, add before </dict>:\n'
        '         <key>FLTCodePushEnabled</key>\n'
        '         <true/>\n'
        '         <key>FLTCodePushReleaseVersion</key>\n'
        '         <string>$version</string>\n'
        '\n'
        '  PUBSPEC:\n'
        '    a. Add to pubspec.yaml dependencies:\n'
        '         flutterplaza_code_push: ^0.1.0\n'
        '    b. Run: flutter pub get',
      );

      return ExitCode.success.code;
    } catch (e) {
      final appId = createdAppId;
      if (appId != null) {
        // Once the server has the app, no downstream failure may be
        // reported as a failure to create it — that sends the operator
        // back to `init` for a SECOND app. The spinner may still be
        // running (id recording / scaffolding sit after the 201);
        // leaving it spinning reads as "still creating".
        if (!progressResolved) {
          progressResolved = true;
          progress.complete('App created');
        }
        _logger.err(
          'App $appId was created, but "fcp codepush init" could not '
          'finish: $e\n'
          'Do NOT re-run "fcp codepush init" — that would create a '
          'SECOND app. Pass --app-id $appId to the codepush commands, '
          'and complete any native setup steps by hand.',
        );
        return ExitCode.software.code;
      }
      // The create request may have arrived even though no answer did:
      // the same second-app trap as above, one step earlier.
      progress.fail(
        connectionFailureMessage(
              e,
              serverUrl,
              ifSent: const IfSent.mayHave(
                'the app may have been created',
                check: 'Run "fcp codepush apps list" to see whether it is '
                    'there. If it is, run "fcp codepush init --app-id <id>" '
                    'in this project: running "fcp codepush init" again '
                    'would create a second app.',
              ),
            ) ??
            'Failed: $e',
      );
      return ExitCode.software.code;
    } finally {
      httpClient.close();
    }
  }

  String? _readPubspecVersion() {
    final pubspec = File('pubspec.yaml');
    if (!pubspec.existsSync()) return null;
    final match = RegExp(r'^version:\s*(.+)$', multiLine: true)
        .firstMatch(pubspec.readAsStringSync());
    return match?.group(1)?.trim();
  }

  // ── Android setup ─────────────────────────────────────────────

  void _setupAndroid(
    String appId,
    String version, {
    String? storedSigningKeyPath,
  }) {
    final androidDir = Directory('android/app/src/main');
    if (!androidDir.existsSync()) {
      _logger.detail('No android directory — skipping Android setup.');
      return;
    }

    final progress = _logger.progress('Setting up Android');

    // 1. Create codepush.yaml in assets. Include the signing public key
    // when one exists so devices verify patch signatures (parity with the
    // FLTCodePushPublicKey Info.plist entry on iOS).
    final assetsDir = Directory('${androidDir.path}/assets');
    if (!assetsDir.existsSync()) assetsDir.createSync(recursive: true);
    final configFile = File('${assetsDir.path}/codepush.yaml');
    var keyBlock =
        _publicKeyYamlBlock(storedSigningKeyPath: storedSigningKeyPath);
    if (keyBlock.isEmpty && configFile.existsSync()) {
      // No local key (CI, different machine, post-rotation) — keep a key
      // previously injected by `fcp codepush keys register` rather than
      // silently disabling signature verification on devices.
      final match =
          kPublicKeyYamlBlockPattern.firstMatch(configFile.readAsStringSync());
      if (match != null) {
        keyBlock = match.group(0)!;
        if (!keyBlock.endsWith('\n')) keyBlock = '$keyBlock\n';
        _logger.warn(
          'Preserved the existing public_key in codepush.yaml (no local '
          'signing key found). If you rotated keys, run '
          '`fcp codepush keys register` to embed the new one.',
        );
      }
    }
    configFile.writeAsStringSync(
      'enabled: true\nrelease_version: "$version"\n$keyBlock',
    );

    // 2. Find the package name and source directory
    final manifest = File('${androidDir.path}/AndroidManifest.xml');
    if (!manifest.existsSync()) {
      progress.fail('AndroidManifest.xml not found');
      return;
    }
    final manifestContent = manifest.readAsStringSync();

    // Find package name from manifest, build.gradle.kts, or build.gradle
    var packageName =
        RegExp(r'package="([^"]+)"').firstMatch(manifestContent)?.group(1);
    if (packageName == null) {
      // Try build.gradle.kts
      for (final gradleFile in [
        File('android/app/build.gradle.kts'),
        File('android/app/build.gradle'),
      ]) {
        if (gradleFile.existsSync()) {
          final gradleContent = gradleFile.readAsStringSync();
          final nsMatch =
              RegExp(r'namespace\s*[=:]\s*["\x27]([^"\x27]+)["\x27]')
                  .firstMatch(gradleContent);
          if (nsMatch != null) {
            packageName = nsMatch.group(1);
            break;
          }
          final appIdMatch =
              RegExp(r'applicationId\s*[=:]\s*["\x27]([^"\x27]+)["\x27]')
                  .firstMatch(gradleContent);
          if (appIdMatch != null) {
            packageName = appIdMatch.group(1);
            break;
          }
        }
      }
    }

    if (packageName == null) {
      progress.fail('Could not find package name. Check build.gradle.');
      return;
    }

    // 3. Create CodePushApp.kt
    final kotlinDir = Directory(
      '${androidDir.path}/kotlin/${packageName.replaceAll('.', '/')}',
    );
    if (!kotlinDir.existsSync()) kotlinDir.createSync(recursive: true);
    final codePushAppFile = File('${kotlinDir.path}/CodePushApp.kt');
    // Hoisted out of the branch: an upgrade run used to print both
    // "Updated: CodePushApp.kt (…)" and, in the summary below,
    // "Created: CodePushApp.kt" for the same file.
    var codePushAppSummary = 'Created: CodePushApp.kt';
    if (!codePushAppFile.existsSync()) {
      codePushAppFile.writeAsStringSync(codePushAppKotlinSource(packageName));
    } else {
      // Upgrade a CodePushApp.kt generated by an older CLI version: one
      // that skipped the copy when the file already existed, and/or one
      // built on the deprecated v1-embedding base class. What to write,
      // say and warn is decided by a pure function so the dispatch is
      // testable — see reconcileCodePushAppSource.
      final outcome = reconcileCodePushAppSource(
        codePushAppFile.readAsStringSync(),
      );
      final upgradedSource = outcome.source;
      if (upgradedSource != null) {
        codePushAppFile.writeAsStringSync(upgradedSource);
      }
      for (final note in outcome.notes) {
        _logger.info('  $note');
      }
      for (final warning in outcome.warnings) {
        _logger.warn('  $warning');
      }
      codePushAppSummary = outcome.summary;
    }

    // 4. Update AndroidManifest.xml: use CodePushApp and ensure the INTERNET
    // permission. `flutter create` only declares INTERNET in the debug/profile
    // manifests, so a --release build cannot reach the update server without
    // this — code push silently fails at runtime (SocketException).
    final updatedManifest = computeManifestUpdate(manifestContent);
    if (updatedManifest != null) {
      manifest.writeAsStringSync(updatedManifest);
    }
    if (!manifestContent.contains('android:name="\${applicationName}"') &&
        !manifestContent.contains('CodePushApp')) {
      // Custom Application class (possibly per-flavor) — the INTERNET fix
      // was written above if needed, but the Application wiring is left to
      // the user.
      final existingClass =
          findApplicationClassName(manifestContent) ?? '(unknown)';
      _logger.warn(
        'AndroidManifest.xml already has a custom Application class: '
        '$existingClass\n'
        '  Add this to its onCreate() BEFORE super.onCreate():\n'
        '    try {\n'
        '      val dest = java.io.File(filesDir, "codepush.yaml")\n'
        '      assets.open("codepush.yaml").use { i ->\n'
        '        dest.outputStream().use { o -> i.copyTo(o) }\n'
        '      }\n'
        '    } catch (e: Exception) {\n'
        '      android.util.Log.e("CodePushApp", "Failed to copy codepush.yaml", e)\n'
        '    }',
      );
    }

    progress.complete('Android configured');
    _logger.info('  Created: assets/codepush.yaml');
    _logger.info('  $codePushAppSummary');
    _logger.info(
      updatedManifest != null
          ? '  Updated: AndroidManifest.xml'
          : '  AndroidManifest.xml: already configured',
    );
  }

  /// Returns a `public_key: |` YAML block for codepush.yaml when a local
  /// signing public key exists, or an empty string otherwise. With a key
  /// in the config, devices require a valid patch signature; without one,
  /// only integrity checks run.
  String _publicKeyYamlBlock({String? storedSigningKeyPath}) {
    // Prefer the public key sitting next to the stored signing key (covers
    // `keys generate --output-dir <custom>`), then the default location.
    final candidates = <String>[
      if (storedSigningKeyPath != null && storedSigningKeyPath.isNotEmpty)
        '${File(storedSigningKeyPath).parent.path}/'
            '${CodePushClient.signingPublicKeyName}',
      '${CodePushClient.resolveSigningKeyDir()}/'
          '${CodePushClient.signingPublicKeyName}',
    ];
    for (final candidate in candidates) {
      final publicKeyFile = File(candidate);
      if (!publicKeyFile.existsSync()) continue;
      final String pem;
      try {
        pem = publicKeyFile.readAsStringSync().trim();
      } on FileSystemException catch (e) {
        _logger.warn(
          'Could not read ${publicKeyFile.path}: $e — continuing without '
          'embedding the public key.',
        );
        continue;
      }
      if (pem.isEmpty) continue;
      final indented =
          pem.split('\n').map((line) => '  ${line.trim()}').join('\n');
      return 'public_key: |\n$indented\n';
    }
    return '';
  }

  // ── iOS setup ─────────────────────────────────────────────────

  Future<void> _setupIos(String version) async {
    final plistFile = File('ios/Runner/Info.plist');
    if (!plistFile.existsSync()) {
      _logger.detail('No ios/Runner/Info.plist — skipping iOS setup.');
      return;
    }

    final progress = _logger.progress('Setting up iOS');
    var content = plistFile.readAsStringSync();

    // Add FLTCodePushEnabled if not present
    if (!content.contains('FLTCodePushEnabled')) {
      // Read the public key if it exists, for signature verification.
      var publicKeyBlock = '';
      // Through the shared resolver so this agrees with what `init`
      // just generated or migrated, and with what `keys register`
      // uploads AND what signs patches — the rc entry wins when it
      // names a live key (round 4: uploading the directory's key while
      // the rc signs with another would register a key that never
      // signs anything).
      final publicKeyFile =
          File(await CodePushClient.resolveActivePublicKeyPath());
      if (publicKeyFile.existsSync()) {
        final pem = publicKeyFile.readAsStringSync().trim();
        publicKeyBlock = '\t<key>FLTCodePushPublicKey</key>\n'
            '\t<string>$pem</string>\n';
      }

      content = content.replaceFirst(
        '</dict>\n</plist>',
        '\t<key>FLTCodePushEnabled</key>\n'
            '\t<true/>\n'
            '\t<key>FLTCodePushReleaseVersion</key>\n'
            '\t<string>$version</string>\n'
            '$publicKeyBlock'
            '</dict>\n</plist>',
      );
      plistFile.writeAsStringSync(content);
    } else {
      // Update the version
      content = content.replaceAllMapped(
        RegExp(
          r'<key>FLTCodePushReleaseVersion</key>\s*<string>[^<]*</string>',
        ),
        (_) =>
            '<key>FLTCodePushReleaseVersion</key>\n\t<string>$version</string>',
      );
      plistFile.writeAsStringSync(content);
    }

    progress.complete('iOS configured');
    _logger.info(
        '  Updated: Info.plist (FLTCodePushEnabled, release version, public key)');
  }

  // ── pubspec.yaml setup ────────────────────────────────────────

  void _setupPubspec() {
    final pubspec = File('pubspec.yaml');
    if (!pubspec.existsSync()) return;

    var content = pubspec.readAsStringSync();

    if (content.contains('flutterplaza_code_push')) {
      _logger.detail('flutterplaza_code_push already in pubspec.yaml');
      return;
    }

    final progress = _logger.progress('Adding SDK dependency');

    // Add after the flutter sdk dependency
    final flutterSdkMatch = RegExp(
      r'(  flutter:\s*\n\s+sdk: flutter\n)',
    ).firstMatch(content);

    if (flutterSdkMatch != null) {
      content = content.replaceFirst(
        flutterSdkMatch.group(0)!,
        '${flutterSdkMatch.group(0)!}'
        '  flutterplaza_code_push: ^0.1.0\n',
      );
      pubspec.writeAsStringSync(content);
      progress.complete('Added flutterplaza_code_push to pubspec.yaml');
    } else {
      progress.fail(
        'Could not auto-add dependency. '
        'Add "flutterplaza_code_push: ^0.1.0" to pubspec.yaml manually.',
      );
    }
  }
}
