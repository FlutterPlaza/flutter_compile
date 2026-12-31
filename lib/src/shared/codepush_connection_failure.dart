import 'dart:async';
import 'dart:io';

import 'package:flutter_compile/src/shared/codepush_server_url.dart';
import 'package:flutter_compile/src/shared/constants.dart';

/// Why a request to the code push server got no usable answer.
enum ConnectionFailureKind {
  /// Nothing accepted the connection at that address.
  refused,

  /// The host name does not resolve.
  hostNotFound,

  /// There is no network route to the address.
  unreachable,

  /// No answer arrived in time.
  timedOut,

  /// A secure connection could not be set up.
  tls,

  /// The connection failed some other way: dropped, reset, or answered
  /// by something that does not speak HTTP.
  other,
}

/// How far a request had got when it failed.
enum RequestStage {
  /// The connection was still being opened. Nothing was sent.
  connecting,

  /// The connection was open and the request was being sent, or had
  /// been. The server may have received it and acted on it.
  sent,
}

/// A connection-level failure of one request, together with the stage
/// it happened at.
///
/// The stage cannot be read off the error: "timed out" and "network is
/// unreachable" are raised both while connecting and on an open
/// connection, and only the code making the request knows which it
/// was. [requestStep] records it.
class RequestFailure implements Exception {
  const RequestFailure(this.cause, this.stage);

  /// The error as it was raised.
  final Object cause;

  /// Where the request had got to.
  final RequestStage stage;

  /// The cause's own text, so a caller that prints the error says what
  /// it said before the stage was recorded.
  @override
  String toString() => '$cause';
}

/// Runs [step], one stage of a request, and turns a connection-level
/// failure into a [RequestFailure] carrying [stage]. Any other error —
/// an address that is not a URL, a body that is not JSON — passes
/// through untouched.
Future<T> requestStep<T>(
  RequestStage stage,
  Future<T> Function() step,
) async {
  try {
    return await step();
  } on RequestFailure {
    rethrow;
  } catch (error, stackTrace) {
    if (connectionFailureKind(error) == null) rethrow;
    Error.throwWithStackTrace(RequestFailure(error, stage), stackTrace);
  }
}

/// [requestStep] for opening the connection: nothing has been sent.
Future<T> whileConnecting<T>(Future<T> Function() step) =>
    requestStep(RequestStage.connecting, step);

/// [requestStep] for everything from sending the request to reading
/// the answer: the server may have received it.
Future<T> onceSent<T>(Future<T> Function() step) =>
    requestStep(RequestStage.sent, step);

/// What to tell the user when a request may have reached the server
/// before the connection was lost.
///
/// "Try again" is the wrong advice there: the server may have done the
/// work, and a second `release` creates a second release. Every advice
/// opens with the same words — the request may have reached the
/// server — and each command adds what its request may have done there
/// and how to find out.
class IfSent {
  /// The request may have changed something on the server. [outcome]
  /// names it ("the release may have been created") and [check] is the
  /// sentence that says how to find out before the command is run
  /// again.
  const IfSent.mayHave(String outcome, {required String check})
      : advice = '$_mayHaveArrived: $outcome. $check';

  /// A second request would change nothing; [why] is the sentence that
  /// says so.
  const IfSent.harmless(String why) : advice = '$_mayHaveArrived. $why';

  /// Nothing is known about what the request does.
  static const unknown = IfSent.harmless(
    'Check what it did there before you run the command again.',
  );

  /// The request only reads.
  static const readOnly = IfSent.harmless(
    'It only reads from the server, so nothing was changed there.',
  );

  /// The sentences shown to the user.
  final String advice;
}

const _mayHaveArrived = 'The request may have reached the server';

// Windows reports these through localized messages, so the text checks
// below cannot be relied on there. None of the values is an error
// number a connection attempt produces on macOS or Linux.
const _windowsRefused = {1225, 10061};
const _windowsTimedOut = {121, 10060};
const _windowsUnreachable = {1231, 1232, 10051, 10065};

/// What [HttpClient.connectionTimeout] raises. It can only come from
/// opening a connection.
const _connectDeadlineText = 'HTTP connection timed out';

/// Classifies [error], or returns null when it is not a connection-level
/// failure — a rejected login, an unexpected response body, a local file
/// error — so callers keep their own wording for those.
ConnectionFailureKind? connectionFailureKind(Object error) {
  if (error is RequestFailure) return connectionFailureKind(error.cause);
  if (error is TimeoutException) return ConnectionFailureKind.timedOut;
  if (error is TlsException) return ConnectionFailureKind.tls;
  if (error is HttpException) return ConnectionFailureKind.other;
  if (error is! SocketException) return null;

  final osError = error.osError;
  final text = '${error.message} ${osError?.message ?? ''}'.toLowerCase();
  final code = osError?.errorCode;
  if (text.contains('failed host lookup')) {
    return ConnectionFailureKind.hostNotFound;
  }
  if (text.contains('timed out') || _windowsTimedOut.contains(code)) {
    return ConnectionFailureKind.timedOut;
  }
  if (text.contains('refused') || _windowsRefused.contains(code)) {
    return ConnectionFailureKind.refused;
  }
  if (text.contains('unreachable') ||
      text.contains('no route to host') ||
      text.contains('host is down') ||
      text.contains('network is down') ||
      _windowsUnreachable.contains(code)) {
    return ConnectionFailureKind.unreachable;
  }
  return ConnectionFailureKind.other;
}

/// Whether the request may have reached the server before [error]
/// stopped it.
///
/// A [RequestFailure] answers with its stage. For any other error the
/// stage is unknown, and only the failures that cannot happen on an
/// open connection — a host name that does not resolve, a refused
/// connection, the connect deadline, a failed TLS handshake — count as
/// "nothing was sent". Everything else counts as possibly sent: telling
/// someone to repeat a request the server already acted on is the
/// mistake that costs something.
bool requestMayHaveBeenSent(Object error) {
  if (error is RequestFailure) return error.stage == RequestStage.sent;
  if (error is HandshakeException || error is CertificateException) {
    return false;
  }
  if (error is SocketException) {
    if (error.message.startsWith(_connectDeadlineText)) return false;
    final kind = connectionFailureKind(error);
    return kind != ConnectionFailureKind.hostNotFound &&
        kind != ConnectionFailureKind.refused;
  }
  return true;
}

/// What to tell the user when [error] stopped a command from getting an
/// answer from the code push server at [serverUrl], or null when
/// [error] is neither a connection failure (see [connectionFailureKind])
/// nor an [UnusableServerUrl].
///
/// Three cases, three lines each (two for the last):
///
///  * Nothing was sent — the server could not be reached. The message
///    names the server, says what to check, and says how to choose
///    another server, naming the default when a different one failed.
///  * The request may have been sent (see [requestMayHaveBeenSent]) —
///    the connection was lost, or no answer came. The message names the
///    server, gives [ifSent]'s advice in place of "try again", and says
///    how to choose another server.
///  * The address is not one a request can be sent to. The message
///    says what is wrong with it and how to replace it.
///
/// The message is built from the server address and the failure's own
/// description only — never from request headers, the request URL, or
/// anything else in the saved configuration — and carries no stack
/// trace.
///
/// With [oneLine] the lines are joined by spaces, for structured
/// output.
String? connectionFailureMessage(
  Object error,
  String serverUrl, {
  bool oneLine = false,
  IfSent ifSent = IfSent.unknown,
}) {
  final separator = oneLine ? ' ' : '\n';
  if (error is UnusableServerUrl) return error.lines.join(separator);

  final kind = connectionFailureKind(error);
  if (kind == null) return null;
  final cause = error is RequestFailure ? error.cause : error;

  final isDefault =
      normalizeServerUrl(serverUrl) == Constants.codePushDefaultServer;
  final server =
      '${displayServerUrl(serverUrl)}${isDefault ? ' (the default)' : ''}';

  const remedy = 'To use a different server, run '
      '"fcp codepush login --server <url>" or '
      '"fcp config set codepush_server <url>".';
  final choose = isDefault
      ? remedy
      : '$remedy The default is ${Constants.codePushDefaultServer}.';

  if (requestMayHaveBeenSent(error)) {
    final what = kind == ConnectionFailureKind.timedOut
        ? 'The code push server at $server did not answer in time.'
        : 'The connection to the code push server at $server was lost '
            'before its answer arrived${_reason(cause)}.';
    final ifItRepeats = isDefault
        ? 'If this keeps happening, check your network connection, VPN or '
            'proxy.'
        : 'If this keeps happening, check that the address is right, '
            'including http:// or https://, and your network connection.';
    return [what, ifSent.advice, '$ifItRepeats $choose'].join(separator);
  }

  final String what;
  final String check;
  switch (kind) {
    case ConnectionFailureKind.refused:
      what = 'the connection was refused';
      check = isDefault
          ? 'Check your network connection, VPN or proxy, then try again.'
          : 'Check that the server is running and that the address is '
              'right.';
    case ConnectionFailureKind.hostNotFound:
      what = 'its host name could not be found';
      check = isDefault
          ? 'Check your internet connection, then try again.'
          : 'Check the address for a typo, and your network connection.';
    case ConnectionFailureKind.unreachable:
      what = 'there is no network route to it';
      check = 'Check your network connection, VPN or proxy, then try again.';
    case ConnectionFailureKind.timedOut:
      what = 'it did not answer in time';
      check = isDefault
          ? 'Check your internet connection, VPN or firewall, then try '
              'again.'
          : 'Check that the server is running and can be reached from '
              'this machine, then try again.';
    case ConnectionFailureKind.tls:
      what = 'a secure connection could not be set up${_reason(cause)}';
      check = isDefault
          ? "Check this machine's date and time, and that no proxy is "
              'intercepting the connection.'
          : 'Check that the address uses the right scheme (https:// for '
              'a secure server, http:// for a plain one), that this '
              "machine trusts the server's certificate, and its date and "
              'time.';
    case ConnectionFailureKind.other:
      what = 'the connection failed${_reason(cause)}';
      check = isDefault
          ? 'Check your network connection, then try again.'
          : 'Check that the address is right, including http:// or '
              'https://, and that the server is running.';
  }

  return [
    'Could not reach the code push server at $server: $what.',
    check,
    choose,
  ].join(separator);
}

/// The failure's own short description, as ` (…)`, or '' when it has
/// none. Reads the message fields rather than `toString()`: an
/// [HttpException] prints the full request URL, query included.
String _reason(Object error) {
  final String raw;
  if (error is SocketException) {
    raw = _firstNonBlank(error.osError?.message, error.message);
  } else if (error is TlsException) {
    raw = _firstNonBlank(error.osError?.message, error.message);
  } else if (error is HttpException) {
    raw = error.message;
  } else {
    raw = '';
  }
  var reason = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  while (reason.endsWith('.')) {
    reason = reason.substring(0, reason.length - 1);
  }
  if (reason.isEmpty) return '';
  if (reason.length > 160) reason = '${reason.substring(0, 160)}…';
  return ' ($reason)';
}

String _firstNonBlank(String? first, String second) =>
    first != null && first.trim().isNotEmpty ? first : second;
