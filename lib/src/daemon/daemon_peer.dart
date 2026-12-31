import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_compile/src/commands/config_command.dart';
import 'package:flutter_compile/src/commands/doctor_command.dart';
import 'package:flutter_compile/src/commands/sdk_commands/_sdk_list.dart';
import 'package:flutter_compile/src/commands/status_command.dart';
import 'package:flutter_compile/src/daemon/file_watcher.dart';
import 'package:flutter_compile/src/shared/codepush_client.dart';
import 'package:flutter_compile/src/shared/codepush_connection_failure.dart';
import 'package:flutter_compile/src/shared/constants.dart';
import 'package:flutter_compile/src/shared/functions.dart';
import 'package:flutter_compile/src/version.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as rpc;
import 'package:mason_logger/mason_logger.dart';
import 'package:stream_channel/stream_channel.dart';

class DaemonPeer {
  DaemonPeer({required Logger logger, StreamChannel<String>? channel})
      : _channel = channel;

  final StreamChannel<String>? _channel;
  late rpc.Peer _peer;
  FileWatcher? _watcher;

  Future<void> start() async {
    final channel = _channel ?? _createStdioChannel();
    _peer = rpc.Peer(channel);

    _registerMethods();
    _startFileWatcher();

    _peer.listen();

    // Send connected notification
    _peer.sendNotification('daemon.connected', {
      'version': packageVersion,
      'pid': pid,
    });

    await _peer.done;
    _watcher?.stop();
  }

  StreamChannel<String> _createStdioChannel() {
    final input = stdin.transform(utf8.decoder).transform(const LineSplitter());
    final output = _StdoutStringSink();
    return StreamChannel<String>(input, output);
  }

  /// The optional `directory` parameter as a [Directory], or null when
  /// the caller did not send one (JSON-RPC parameter access throws
  /// rather than returning null — the same try/catch the `sdk.use`
  /// methods use, factored out so the config methods cannot drift from
  /// it). A blank string reads as absent.
  static Directory? _optionalDirectory(rpc.Parameters params) {
    try {
      final value = params['directory'].asString;
      return value.trim().isEmpty ? null : Directory(value);
    } catch (_) {
      return null;
    }
  }

  /// Awaits one code push server [call] for an RPC method.
  ///
  /// When the server cannot be reached, when the connection is lost
  /// before its answer, or when the saved address cannot be used, the
  /// caller gets an RPC error that says so on one line and how to
  /// choose another server — not the raw exception with its stack
  /// trace, which is what an uncaught error is turned into.
  static Future<T> _serverCall<T>(String serverUrl, Future<T> call) async {
    try {
      return await call;
    } catch (e) {
      // Every method that comes through here only reads.
      final message = connectionFailureMessage(
        e,
        serverUrl,
        oneLine: true,
        ifSent: IfSent.readOnly,
      );
      if (message == null) rethrow;
      throw rpc.RpcException(-32603, message);
    }
  }

  void _registerMethods() {
    _peer.registerMethod('sdk.list', () async {
      return await gatherSdkList();
    });

    _peer.registerMethod('sdk.global.get', () async {
      final version = await F.readGlobalSdkVersion();
      return {'version': version};
    });

    _peer.registerMethod('sdk.global.set', (rpc.Parameters params) async {
      final version = params['version'].asString;
      if (!F.isSdkInstalled(version)) {
        throw rpc.RpcException(
          -32602,
          'Flutter SDK "$version" is not installed.',
        );
      }

      final home = F.homeDir();
      final rcConfigFile = File('$home/.flutter_compilerc');
      await F.writeKeyValueToRcConfig(
        rcConfigFile,
        Constants.globalSdkVersionKey,
        version,
      );

      final sdkPath = F.sdkVersionPath(version);

      // Update shell config with SDK manager PATH block
      await F.updateShellSdkPath(sdkPath);

      return {'version': version};
    });

    _peer.registerMethod('sdk.use.get', (rpc.Parameters params) async {
      String? directory;
      try {
        directory = params['directory'].asString;
      } catch (_) {
        // Parameter not provided, use default
      }
      final version = await F.readProjectSdkVersion(directory);
      return {'version': version};
    });

    _peer.registerMethod('sdk.use.set', (rpc.Parameters params) async {
      final version = params['version'].asString;
      String? directory;
      try {
        directory = params['directory'].asString;
      } catch (_) {
        // Parameter not provided, use default
      }

      if (!F.isSdkInstalled(version)) {
        throw rpc.RpcException(
          -32602,
          'Flutter SDK "$version" is not installed.',
        );
      }

      final dir = directory ?? Directory.current.path;
      final file = File('$dir/${Constants.flutterVersionFile}');
      await file.writeAsString('$version\n');

      return {'version': version};
    });

    _peer.registerMethod('doctor', () async {
      return await gatherDoctorChecks();
    });

    // The three config RPCs are the IDE's config surface, so they carry
    // the same project-override advisory the human CLI prints — without
    // it they report a machine-wide `codepush_app_id` that the next
    // `fcp codepush patch` in that project will not use. `directory` is
    // optional and follows the `sdk.use` idiom: an IDE that knows its
    // workspace root should pass it, since the daemon's own working
    // directory is not necessarily the project's.
    _peer.registerMethod('config.list', (rpc.Parameters params) async {
      return await configListPayload(
        projectDir: _optionalDirectory(params),
      );
    });

    _peer.registerMethod('config.get', (rpc.Parameters params) async {
      final key = normalizeConfigKey(params['key'].asString);
      final home = F.homeDir();
      final rcConfigFile = File('$home/.flutter_compilerc');
      final value = await F.readValueForKeyFromRcConfig(rcConfigFile, key);
      final advisory = await projectScopedKeyAdvisoryFor(
        key,
        projectDir: _optionalDirectory(params),
      );
      return {
        'key': key,
        'value': value,
        if (advisory != null) 'advisory': advisory.toJson(),
      };
    });

    _peer.registerMethod('config.set', (rpc.Parameters params) async {
      final key = normalizeConfigKey(params['key'].asString);
      final given = params['value'].asString;
      final refusal = configValueRefusal(key, given);
      if (refusal != null) throw rpc.RpcException.invalidParams(refusal);
      final value = configValueToSave(key, given);
      final home = F.homeDir();
      final rcConfigFile = File('$home/.flutter_compilerc');
      await F.writeKeyValueToRcConfig(rcConfigFile, key, value);
      final advisory = await projectScopedKeyAdvisoryFor(
        key,
        projectDir: _optionalDirectory(params),
      );
      return {
        'key': key,
        'value': value,
        if (advisory != null) 'advisory': advisory.toJson(),
      };
    });

    _peer.registerMethod('status', () async {
      return await gatherStatus();
    });

    _peer.registerMethod('version', () {
      return {'version': packageVersion};
    });

    _peer.registerMethod('shutdown', () async {
      // Schedule close after returning the response
      Future<void>.delayed(Duration.zero, () async {
        _watcher?.stop();
        await _peer.close();
      });
      return {'ok': true};
    });

    // --- Code Push RPC methods ---

    _peer.registerMethod('codepush.status', (rpc.Parameters params) async {
      final token = await CodePushClient.getStoredToken();
      if (token == null || token.isEmpty) {
        throw rpc.RpcException(-32600, 'Not logged in to code push.');
      }

      String? appId;
      try {
        appId = params['app_id'].asString;
      } catch (_) {
        // Same optional `directory` the config RPCs take, and it
        // matters more here: this is the call whose answer SELECTS the
        // app the panel shows. Without it a client could read a
        // project-accurate id from `config.get` and the machine-wide
        // fallback from here, for the same workspace.
        appId = await CodePushClient.getAppId(
          projectDir: _optionalDirectory(params),
        );
      }
      if (appId == null || appId.isEmpty) {
        throw rpc.RpcException(-32602, 'app_id is required.');
      }

      final serverUrl = await CodePushClient.getServerUrl();
      final client = CodePushClient(serverUrl: serverUrl);
      try {
        final result = await _serverCall(
          serverUrl,
          client.listReleases(token: token, appId: appId),
        );
        if (result['status_code'] != 200) {
          throw rpc.RpcException(
            -32603,
            result['error'] as String? ?? 'Server error',
          );
        }
        return result;
      } finally {
        client.close();
      }
    });

    _peer.registerMethod('codepush.account', () async {
      final token = await CodePushClient.getStoredToken();
      if (token == null || token.isEmpty) {
        throw rpc.RpcException(-32600, 'Not logged in to code push.');
      }

      final serverUrl = await CodePushClient.getServerUrl();
      final client = CodePushClient(serverUrl: serverUrl);
      try {
        final result = await _serverCall(
          serverUrl,
          client.getAccount(token),
        );
        if (result['status_code'] != 200) {
          throw rpc.RpcException(
            -32603,
            result['error'] as String? ?? 'Server error',
          );
        }
        return result;
      } finally {
        client.close();
      }
    });

    _peer.registerMethod('codepush.patches', (rpc.Parameters params) async {
      final token = await CodePushClient.getStoredToken();
      if (token == null || token.isEmpty) {
        throw rpc.RpcException(-32600, 'Not logged in to code push.');
      }

      final releaseId = params['release_id'].asString;
      final serverUrl = await CodePushClient.getServerUrl();
      final client = CodePushClient(serverUrl: serverUrl);
      try {
        final result = await _serverCall(
          serverUrl,
          client.listPatches(token: token, releaseId: releaseId),
        );
        if (result['status_code'] != 200) {
          throw rpc.RpcException(
            -32603,
            result['error'] as String? ?? 'Server error',
          );
        }
        return result;
      } finally {
        client.close();
      }
    });
  }

  void _startFileWatcher() {
    final home = F.homeDir();
    final rcPath = '$home/.flutter_compilerc';
    final projectVersionPath =
        '${Directory.current.path}/${Constants.flutterVersionFile}';

    _watcher = FileWatcher(
      paths: [rcPath, projectVersionPath],
      onChanged: (path) async {
        if (path == rcPath) {
          // Check if SDK version changed
          final globalVersion = await F.readGlobalSdkVersion();
          final projectVersion = await F.readProjectSdkVersion();
          _peer.sendNotification('sdk.changed', {
            'global': globalVersion,
            'project': projectVersion,
          });

          // Also send config changed
          final config = await gatherConfig();
          _peer.sendNotification('config.changed', config);
        } else {
          // .flutter-version changed
          final globalVersion = await F.readGlobalSdkVersion();
          final projectVersion = await F.readProjectSdkVersion();
          _peer.sendNotification('sdk.changed', {
            'global': globalVersion,
            'project': projectVersion,
          });
        }
      },
    );
    _watcher!.start();
  }
}

class _StdoutStringSink implements StreamSink<String> {
  final _doneCompleter = Completer<void>();

  @override
  void add(String event) {
    stdout.writeln(event);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    stderr.writeln('Error: $error');
  }

  @override
  Future<void> addStream(Stream<String> stream) {
    return stream.forEach(add);
  }

  @override
  Future<void> close() {
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    return _doneCompleter.future;
  }

  @override
  Future<void> get done => _doneCompleter.future;
}
