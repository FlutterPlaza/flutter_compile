import 'package:flutter_compile/src/shared/constants.dart';

/// Checks [raw] as a code push server address.
///
/// Returns `(address, null)` with the address in the form the commands
/// use — no surrounding whitespace, no trailing slash, scheme and host
/// in lower case, no default port — or `(null, problem)` when it is not
/// an absolute http(s) address. The problem completes "… cannot be
/// used: ".
///
/// Every request is built by appending a path to the address, which is
/// why the form matters: a trailing slash sends `//api/…`, and a query
/// or a fragment swallows the path.
(String?, String?) checkServerUrl(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return (null, 'it is empty');
  if (value.contains(RegExp(r'\s'))) {
    return (null, 'it contains white space');
  }
  final uri = Uri.tryParse(value);
  if (uri == null) return (null, _notAUrl);
  if (!uri.isScheme('http') && !uri.isScheme('https')) {
    return (null, 'it must start with http:// or https://');
  }
  if (uri.host.isEmpty) return (null, 'it has no host name');
  if (uri.hasQuery || uri.hasFragment) {
    return (
      null,
      'it must not contain "?" or "#" (what follows them is not shown here)',
    );
  }
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  return ('${uri.scheme}://${uri.authority}$path', null);
}

const _notAUrl = 'it is not a valid URL';

/// [raw] in the form the commands use (see [checkServerUrl]).
///
/// An address that cannot be used comes back trimmed and otherwise
/// untouched: a value saved by hand or by an earlier version has to
/// fail where it is used, in [UnusableServerUrl]'s words, and must
/// never be replaced by a different server.
String normalizeServerUrl(String raw) => checkServerUrl(raw).$1 ?? raw.trim();

/// What to say when [raw] is given as a server address and cannot be
/// used, or null when it can.
String? serverUrlRefusal(String raw) {
  final problem = checkServerUrl(raw).$2;
  if (problem == null) return null;
  return '${_cannotBeUsed(raw, problem)} Give the full address, for example '
      '${Constants.codePushDefaultServer} (the default).';
}

/// The URL of [path] on the code push server at [serverUrl].
///
/// Every request is built here, so none is sent to an address
/// [checkServerUrl] refuses: this throws [UnusableServerUrl] instead.
Uri serverEndpoint(String serverUrl, String path) {
  final (address, problem) = checkServerUrl(serverUrl);
  if (address == null) {
    throw UnusableServerUrl(serverUrl, problem ?? _notAUrl);
  }
  return Uri.parse('$address$path');
}

/// Thrown in place of a request to a server address that cannot be
/// used. Nothing was sent.
class UnusableServerUrl implements Exception {
  const UnusableServerUrl(this.serverUrl, this.problem);

  /// The address as it was given.
  final String serverUrl;

  /// What is wrong with it (see [checkServerUrl]).
  final String problem;

  /// What to tell the user: what is wrong, then how to replace the
  /// address. The address is shown as [displayServerUrl] shows it.
  List<String> get lines => [
        _cannotBeUsed(serverUrl, problem),
        'Save a full address, for example '
            '${Constants.codePushDefaultServer} (the default), with '
            '"fcp config set codepush_server <url>" or '
            '"fcp codepush login --server <url>".',
      ];

  @override
  String toString() => lines.join(' ');
}

String _cannotBeUsed(String raw, String problem) {
  final shown = raw.trim().isEmpty ? '' : ' "${displayServerUrl(raw)}"';
  return 'The code push server address$shown cannot be used: $problem.';
}

/// [serverUrl] as it may be shown to the user: the address alone,
/// without any user name, password, query or fragment it carries.
String displayServerUrl(String serverUrl) {
  final trimmed = serverUrl.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) {
    // Not a URL with a host, so there are no parts to pick from: cut
    // what follows the first "?" or "#", and what looks like
    // "user:password@" in front.
    return trimmed
        .replaceFirst(RegExp(r'[?#].*$', dotAll: true), '')
        .replaceFirstMapped(
          RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*:/+|/+)?[^/@]*@'),
          (match) => match[1] ?? '',
        );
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
