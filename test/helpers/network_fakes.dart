import 'dart:io';

/// A server address on this machine that nothing is listening on.
///
/// Port 1 rather than a port that was free a moment ago: test files run
/// side by side and bind ports as they go, so a number taken from the
/// range ports are handed out from can belong to another test's server
/// by the time it is used.
const unreachableLoopbackServer = 'http://127.0.0.1:1';

/// Fails every connection attempt with [error] before anything leaves
/// this machine, and records where each attempt was headed.
///
/// Use with [HttpOverrides.runWithHttpOverrides]: the failure is raised
/// where the client decides how to connect, so no name is looked up and
/// no socket is opened — which is what makes it safe to run a command
/// that is about to contact a real server.
class FailingNetwork extends HttpOverrides {
  FailingNetwork(this.error);

  final Exception error;

  /// `scheme://host[:port]/path` of every attempt, in order.
  final attempts = <String>[];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..findProxy = (uri) {
        attempts.add('${uri.origin}${uri.path}');
        throw error;
      };
  }
}
