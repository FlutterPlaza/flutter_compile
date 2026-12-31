import 'dart:async';
import 'dart:io';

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

// Windows reports these through localized messages, so the text checks
// below cannot be relied on there. None of the values is an error
// number a connection attempt produces on macOS or Linux.
const _windowsRefused = {1225, 10061};
const _windowsTimedOut = {121, 10060};
const _windowsUnreachable = {1231, 1232, 10051, 10065};

/// Classifies [error], or returns null when it is not a connection-level
/// failure — a rejected login, an unexpected response body, a local file
/// error — so callers keep their own wording for those.
ConnectionFailureKind? connectionFailureKind(Object error) {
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

/// [serverUrl] as it may be shown to the user: the address alone,
/// without any user name, password, query or fragment it carries.
String displayServerUrl(String serverUrl) {
  final trimmed = serverUrl.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) {
    return trimmed.replaceFirst(RegExp(r'//[^/@]*@'), '//');
  }
  if (uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment) {
    return trimmed;
  }
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
  ).toString();
}

/// What to tell the user when [error] stopped a command from reaching
/// the code push server at [serverUrl], or null when [error] is not a
/// connection failure (see [connectionFailureKind]).
///
/// The message names the server that was tried, says what to check, and
/// says how to choose another server — naming the default one when the
/// server that failed is a different one. It is built from the server
/// address and the failure's own description only — never from request
/// headers, the request URL, or anything else in the saved
/// configuration — and carries no stack trace.
///
/// With [oneLine] the three lines are joined by spaces, for structured
/// output.
String? connectionFailureMessage(
  Object error,
  String serverUrl, {
  bool oneLine = false,
}) {
  final kind = connectionFailureKind(error);
  if (kind == null) return null;

  final isDefault = serverUrl.trim() == Constants.codePushDefaultServer;
  final server =
      '${displayServerUrl(serverUrl)}${isDefault ? ' (the default)' : ''}';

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
      what = 'a secure connection could not be set up${_reason(error)}';
      check = isDefault
          ? "Check this machine's date and time, and that no proxy is "
              'intercepting the connection.'
          : 'Check that the address uses the right scheme (https:// for '
              'a secure server, http:// for a plain one), that this '
              "machine trusts the server's certificate, and its date and "
              'time.';
    case ConnectionFailureKind.other:
      what = 'the connection failed${_reason(error)}';
      check = isDefault
          ? 'Check your network connection, then try again.'
          : 'Check that the address is right, including http:// or '
              'https://, and that the server is running.';
  }

  const remedy = 'To use a different server, run '
      '"fcp codepush login --server <url>" or '
      '"fcp config set codepush_server <url>".';
  return [
    'Could not reach the code push server at $server: $what.',
    check,
    if (isDefault)
      remedy
    else
      '$remedy The default is ${Constants.codePushDefaultServer}.',
  ].join(oneLine ? ' ' : '\n');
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
