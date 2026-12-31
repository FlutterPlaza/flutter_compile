import 'dart:convert';

import 'package:args/command_runner.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/codepush_connection_failure.dart';
import 'package:mason_logger/mason_logger.dart';

class CodePushStatusSubCommand extends Command<int> {
  CodePushStatusSubCommand(this._logger) {
    argParser
      ..addOption(
        'app-id',
        help: 'The app ID to check status for.',
      )
      ..addOption(
        'release-id',
        help:
            'If set, output only the patches for this release (ignored without --json).',
      )
      ..addFlag(
        'json',
        help: 'Output as JSON.',
        negatable: false,
      );
  }

  final Logger _logger;

  @override
  final String name = 'status';
  @override
  final String description = 'Show releases and patches for an app.';

  @override
  Future<int> run() async {
    final asJson = argResults?['json'] == true;
    final releaseId = argResults?['release-id'] as String?;

    final token = await CodePushClient.getStoredToken();
    if (token == null || token.isEmpty) {
      if (asJson) {
        _logger.info(json.encode({'configured': false, 'logged_in': false}));
        return ExitCode.success.code;
      }
      _logger.err('Not logged in. Run "fcp codepush login" first.');
      return ExitCode.software.code;
    }

    var appId = argResults?['app-id'] as String?;
    appId ??= await CodePushClient.getAppId();
    if (appId == null || appId.isEmpty) {
      if (asJson) {
        _logger.info(json.encode({'configured': false, 'logged_in': true}));
        return ExitCode.success.code;
      }
      _logger.err(
        'No app ID specified. Use --app-id, or run '
        '"fcp codepush init --app-id <id>" in this project to record an '
        'EXISTING app id (a bare "fcp codepush init" creates a NEW app) '
        '— the app id is resolved per project now, so a machine-wide '
        '"fcp config set codepush_app_id" is only a fallback for '
        'projects that set none.',
      );
      return ExitCode.usage.code;
    }

    final serverUrl = await CodePushClient.getServerUrl();
    final client = CodePushClient(serverUrl: serverUrl);
    final progress = asJson ? null : _logger.progress('Fetching status');

    try {
      // Patches-only mode: return patches for a specific release.
      if (asJson && releaseId != null && releaseId.isNotEmpty) {
        final patchesResult = await client.listPatches(
          token: token,
          releaseId: releaseId,
        );
        final statusCode = patchesResult['status_code'] as int;
        if (statusCode != 200) {
          // --json is a structured-output contract: emit valid JSON with an
          // explicit error field and exit 0 so callers can parse it.
          _logger.info(json.encode({
            'release_id': releaseId,
            'patches': <Map<String, dynamic>>[],
            'error': patchesResult['error'] ?? 'Unknown',
          }));
          return ExitCode.success.code;
        }
        final patches = patchesResult['patches'] as List<dynamic>? ?? [];
        _logger.info(json.encode({
          'release_id': releaseId,
          'patches': patches,
        }));
        return ExitCode.success.code;
      }

      final releasesResult = await client.listReleases(
        token: token,
        appId: appId,
      );

      final statusCode = releasesResult['status_code'] as int;

      if (statusCode == 401) {
        if (asJson) {
          _logger.info(json.encode({
            'configured': false,
            'logged_in': false,
            'app_id': appId,
          }));
          return ExitCode.success.code;
        }
        progress?.fail('Session expired. Run "fcp codepush login" again.');
        return ExitCode.software.code;
      }

      if (statusCode != 200) {
        if (asJson) {
          _logger.info(json.encode({
            'configured': true,
            'logged_in': true,
            'app_id': appId,
            'releases': <Map<String, dynamic>>[],
            'total_patches': 0,
            'error': releasesResult['error'] ?? 'Unknown',
          }));
          return ExitCode.success.code;
        }
        progress?.fail('Error: ${releasesResult['error'] ?? 'Unknown'}');
        return ExitCode.software.code;
      }

      final releases = releasesResult['releases'] as List<dynamic>? ?? [];
      final appName = releasesResult['app_name'] as String?;

      if (asJson) {
        // A patch count per release, and their total. A count that
        // could not be read is null, never 0, and then so is the total:
        // a reader must be able to tell "no patches" from "not known".
        final pass = _PatchPass(client, token, serverUrl, oneLine: true);
        int? totalPatches = 0;
        final enrichedReleases = <Map<String, dynamic>>[];
        for (final r in releases) {
          final release = Map<String, dynamic>.from(r as Map);
          final rid = release['id'] as String?;
          final count = rid == null ? 0 : (await pass.read(rid))?.length;
          release['patch_count'] = count;
          totalPatches = count == null || totalPatches == null
              ? null
              : totalPatches + count;
          enrichedReleases.add(release);
        }
        // Exit 0 with an `error` field, as for a failed first request:
        // the JSON is the contract, and a reader that got no JSON at
        // all would take the app for one that is not set up.
        _logger.info(json.encode({
          'configured': true,
          'logged_in': true,
          'app_id': appId,
          'app_name': appName,
          'releases': enrichedReleases,
          'total_patches': totalPatches,
          if (pass.incomplete) 'error': pass.whatIsMissing(releases.length),
        }));
        return ExitCode.success.code;
      }

      progress?.complete('Status for app $appId');

      if (releases.isEmpty) {
        _logger.info(
            '\n  No releases yet. Run "fcp codepush release" to create one.');
        return ExitCode.success.code;
      }

      final pass = _PatchPass(client, token, serverUrl, oneLine: false);
      _logger.info('');
      for (final r in releases) {
        final release = r as Map<String, dynamic>;
        _logger.info('  Release ${release['version']}');
        _logger.info('    ID:      ${release['id']}');
        _logger.info('    Created: ${release['created_at']}');

        final patches = await pass.read(release['id'] as String);
        if (patches == null) {
          _logger.info('    Patches: could not be read');
        } else if (patches.isEmpty) {
          _logger.info('    Patches: none');
        } else {
          _logger.info('    Patches:');
          for (final p in patches) {
            final patch = p as Map<String, dynamic>;
            final active = patch['is_active'] == true ? 'active' : 'inactive';
            _logger.info(
              '      #${patch['number']} — $active, ${patch['rollout_percentage']}% rollout (${patch['id']})',
            );
          }
        }
        _logger.info('');
      }

      if (pass.incomplete) {
        // Every release is listed above; what is missing is said last,
        // and the exit code is the one a failed first request gives.
        _logger.err(pass.whatIsMissing(releases.length));
        return ExitCode.software.code;
      }
      return ExitCode.success.code;
    } catch (e) {
      if (asJson) {
        _logger.info(json.encode({
          'configured': false,
          'logged_in': false,
          'releases': <Map<String, dynamic>>[],
          'total_patches': 0,
          'error': connectionFailureMessage(
                e,
                serverUrl,
                oneLine: true,
                ifSent: IfSent.readOnly,
              ) ??
              '$e',
        }));
        return ExitCode.success.code;
      }
      progress?.fail(
        connectionFailureMessage(e, serverUrl, ifSent: IfSent.readOnly) ??
            'Failed: $e',
      );
      return ExitCode.software.code;
    } finally {
      client.close();
    }
  }
}

/// Reads the patches of one release after another.
///
/// A release whose patches cannot be read reads as null — not known —
/// and never as an empty list: "none" and 0 are only ever what the
/// server said. When the server answers with an error for one release,
/// the next one is still asked for. When the connection fails, nothing
/// more is asked: each further try could wait out a deadline, and the
/// releases that are left read as null too.
class _PatchPass {
  _PatchPass(
    this._client,
    this._token,
    this._serverUrl, {
    required this.oneLine,
  });

  final CodePushClient _client;
  final String _token;
  final String _serverUrl;

  /// Whether [whatIsMissing] is one line, for structured output.
  final bool oneLine;

  /// Why the first release that could not be read could not be.
  String? _why;

  /// Whether the connection failed, so that nothing more is asked.
  var _connectionFailed = false;

  /// How many releases were not read.
  var _unread = 0;

  /// Whether the patches of at least one release could not be read.
  bool get incomplete => _unread > 0;

  /// The patches of [releaseId], or null when they could not be read.
  Future<List<dynamic>?> read(String releaseId) async {
    if (!_connectionFailed) {
      try {
        final result = await _client.listPatches(
          token: _token,
          releaseId: releaseId,
        );
        final statusCode = result['status_code'] as int;
        // 404: the release went away after it was listed, and has no
        // patches to show.
        if (statusCode == 200 || statusCode == 404) {
          return result['patches'] as List<dynamic>? ?? const [];
        }
        _why ??= 'The server answered with an error for release $releaseId: '
            '${result['error'] ?? 'HTTP $statusCode'}.';
      } on Exception catch (e) {
        final lost = connectionFailureMessage(
          e,
          _serverUrl,
          oneLine: oneLine,
          ifSent: IfSent.readOnly,
        );
        _connectionFailed = lost != null;
        _why ??=
            lost ?? 'The answer for release $releaseId could not be read: $e';
      }
    }
    _unread++;
    return null;
  }

  /// What to tell the user when [incomplete]: how much is missing, then
  /// why. [releases] is how many releases there are.
  String whatIsMissing(int releases) {
    final lead = 'The patches of $_unread of $releases '
        '${releases == 1 ? 'release' : 'releases'} could not be read, so '
        'the ${oneLine ? 'patch counts are' : 'list above is'} incomplete.';
    return '$lead${oneLine ? ' ' : '\n'}$_why';
  }
}
