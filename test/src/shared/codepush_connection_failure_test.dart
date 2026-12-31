import 'dart:async';
import 'dart:io';

import 'package:flutter_compile/src/shared/codepush_connection_failure.dart';
import 'package:flutter_compile/src/shared/constants.dart';
import 'package:test/test.dart';

/// A [SocketException] as the operating system reports it.
SocketException _socket(String message, [int? errno, String? osMessage]) =>
    SocketException(
      message,
      osError: errno == null ? null : OSError(osMessage ?? message, errno),
    );

void main() {
  const hosted = Constants.codePushDefaultServer;
  const chosen = 'http://localhost:8090';
  const remedy = 'To use a different server, run '
      '"fcp codepush login --server <url>" or '
      '"fcp config set codepush_server <url>".';
  const remedyNamingTheDefault =
      '$remedy The default is https://api.codepush.flutterplaza.com.';

  group('connectionFailureKind', () {
    // Each row is the exception as that platform raises it.
    final rows = <String, (Object, ConnectionFailureKind)>{
      'refused, macOS': (
        _socket('Connection refused', 61),
        ConnectionFailureKind.refused,
      ),
      'refused, Linux': (
        _socket('Connection refused', 111),
        ConnectionFailureKind.refused,
      ),
      'refused, Windows': (
        _socket('The remote computer refused the network connection.', 1225),
        ConnectionFailureKind.refused,
      ),
      'refused, Windows in another language': (
        _socket(
          'Der Remotecomputer hat die Netzwerkverbindung abgelehnt.',
          1225,
        ),
        ConnectionFailureKind.refused,
      ),
      'refused, Windows socket code': (
        _socket('Es konnte keine Verbindung hergestellt werden.', 10061),
        ConnectionFailureKind.refused,
      ),
      'host not found, macOS': (
        _socket(
          "Failed host lookup: 'api.example.invalid'",
          8,
          'nodename nor servname provided, or not known',
        ),
        ConnectionFailureKind.hostNotFound,
      ),
      'host not found, Linux': (
        _socket(
          "Failed host lookup: 'api.example.invalid'",
          -2,
          'Name or service not known',
        ),
        ConnectionFailureKind.hostNotFound,
      ),
      'host not found, Windows': (
        _socket(
          "Failed host lookup: 'api.example.invalid'",
          11001,
          'No such host is known.',
        ),
        ConnectionFailureKind.hostNotFound,
      ),
      'connect deadline of the HTTP client': (
        const SocketException(
          'HTTP connection timed out after 0:00:30.000000, '
          'host: api.example.invalid, port: 443',
        ),
        ConnectionFailureKind.timedOut,
      ),
      'timed out, macOS': (
        _socket('Operation timed out', 60),
        ConnectionFailureKind.timedOut,
      ),
      'timed out, Linux': (
        _socket('Connection timed out', 110),
        ConnectionFailureKind.timedOut,
      ),
      'timed out, Windows': (
        _socket('The semaphore timeout period has expired.', 121),
        ConnectionFailureKind.timedOut,
      ),
      'timed out, Windows in another language': (
        _socket('Das Zeitlimit für die Semaphore wurde erreicht.', 121),
        ConnectionFailureKind.timedOut,
      ),
      'timed out, Windows socket code': (
        _socket('Ein Verbindungsversuch ist fehlgeschlagen.', 10060),
        ConnectionFailureKind.timedOut,
      ),
      'a caller-side deadline': (
        TimeoutException('Future not completed', const Duration(seconds: 10)),
        ConnectionFailureKind.timedOut,
      ),
      'network unreachable, macOS': (
        _socket('Network is unreachable', 51),
        ConnectionFailureKind.unreachable,
      ),
      'no route to host, Linux': (
        _socket('No route to host', 113),
        ConnectionFailureKind.unreachable,
      ),
      'host is down': (
        _socket('Host is down', 64),
        ConnectionFailureKind.unreachable,
      ),
      'network unreachable, Windows in another language': (
        _socket('Der Netzwerkpfad wurde nicht gefunden.', 1231),
        ConnectionFailureKind.unreachable,
      ),
      'host unreachable, Windows socket code': (
        _socket('Ein Socketvorgang konnte nicht ausgeführt werden.', 10065),
        ConnectionFailureKind.unreachable,
      ),
      'certificate not trusted': (
        const HandshakeException('Handshake error in client'),
        ConnectionFailureKind.tls,
      ),
      'certificate rejected': (
        const CertificateException('Certificate is not valid'),
        ConnectionFailureKind.tls,
      ),
      'another TLS failure': (
        const TlsException('Connection terminated during handshake'),
        ConnectionFailureKind.tls,
      ),
      'connection reset': (
        _socket('Connection reset by peer', 54),
        ConnectionFailureKind.other,
      ),
      'closed before an answer': (
        HttpException(
          'Connection closed before full header was received',
          uri: Uri.parse('http://localhost:8090/api/v1/account'),
        ),
        ConnectionFailureKind.other,
      ),
    };

    rows.forEach((name, row) {
      test(name, () {
        expect(connectionFailureKind(row.$1), row.$2);
      });
    });

    test('anything that is not a connection failure is left to the caller', () {
      for (final error in <Object>[
        const FormatException('Unexpected character'),
        StateError('bad state'),
        ArgumentError('No host specified in URI'),
        const FileSystemException('Cannot open file'),
        const ProcessException('open', ['x'], 'No such file', 2),
        'a string',
      ]) {
        expect(connectionFailureKind(error), isNull, reason: '$error');
        expect(
          connectionFailureMessage(error, hosted),
          isNull,
          reason: '$error',
        );
      }
    });
  });

  group('connectionFailureMessage', () {
    test('refused, on a server the developer chose', () {
      expect(
        connectionFailureMessage(_socket('Connection refused', 61), chosen),
        'Could not reach the code push server at http://localhost:8090: '
        'the connection was refused.\n'
        'Check that the server is running and that the address is right.\n'
        '$remedyNamingTheDefault',
      );
    });

    test('host not found, on the default server', () {
      expect(
        connectionFailureMessage(
          _socket(
            "Failed host lookup: 'api.codepush.flutterplaza.com'",
            8,
            'nodename nor servname provided, or not known',
          ),
          hosted,
        ),
        'Could not reach the code push server at '
        'https://api.codepush.flutterplaza.com (the default): its host '
        'name could not be found.\n'
        'Check your internet connection, then try again.\n'
        '$remedy',
      );
    });

    test('timed out, on the default server', () {
      expect(
        connectionFailureMessage(
          const SocketException(
            'HTTP connection timed out after 0:00:30.000000, '
            'host: api.codepush.flutterplaza.com, port: 443',
          ),
          hosted,
        ),
        'Could not reach the code push server at '
        'https://api.codepush.flutterplaza.com (the default): it did not '
        'answer in time.\n'
        'Check your internet connection, VPN or firewall, then try again.\n'
        '$remedy',
      );
    });

    test('unreachable network, on the default server', () {
      expect(
        connectionFailureMessage(_socket('Network is unreachable', 51), hosted),
        'Could not reach the code push server at '
        'https://api.codepush.flutterplaza.com (the default): there is no '
        'network route to it.\n'
        'Check your network connection, VPN or proxy, then try again.\n'
        '$remedy',
      );
    });

    test('TLS failure carries the reason the platform gave', () {
      const error = HandshakeException(
        'Handshake error in client',
        OSError(
          '\n\tCERTIFICATE_VERIFY_FAILED: unable to get local issuer '
          'certificate(handshake.cc:393)',
          336134278,
        ),
      );

      expect(
        connectionFailureMessage(error, 'https://push.example.invalid'),
        'Could not reach the code push server at '
        'https://push.example.invalid: a secure connection could not be '
        'set up (CERTIFICATE_VERIFY_FAILED: unable to get local issuer '
        'certificate(handshake.cc:393)).\n'
        'Check that the address uses the right scheme (https:// for a '
        'secure server, http:// for a plain one), that this machine '
        "trusts the server's certificate, and its date and time.\n"
        '$remedyNamingTheDefault',
      );
      expect(
        connectionFailureMessage(error, hosted),
        contains(
          "Check this machine's date and time, and that no proxy is "
          'intercepting the connection.',
        ),
      );
    });

    test('a dropped connection, on a server the developer chose', () {
      expect(
        connectionFailureMessage(
          HttpException(
            'Connection closed before full header was received',
            uri: Uri.parse('$chosen/api/v1/account'),
          ),
          chosen,
        ),
        'Could not reach the code push server at http://localhost:8090: '
        'the connection failed (Connection closed before full header was '
        'received).\n'
        'Check that the address is right, including http:// or https://, '
        'and that the server is running.\n'
        '$remedyNamingTheDefault',
      );
    });

    test('every kind names the server, a check, and the way to choose another',
        () {
      final errors = <Object>[
        _socket('Connection refused', 61),
        _socket("Failed host lookup: 'x'", 8, 'not known'),
        _socket('Network is unreachable', 51),
        _socket('Operation timed out', 60),
        const HandshakeException('Handshake error in client'),
        _socket('Connection reset by peer', 54),
        TimeoutException('late'),
      ];
      for (final server in [hosted, chosen]) {
        for (final error in errors) {
          final lines = connectionFailureMessage(error, server)!.split('\n');
          expect(lines, hasLength(3), reason: '$error');
          expect(
            lines[0],
            startsWith('Could not reach the code push server at $server'),
            reason: '$error',
          );
          expect(lines[1], startsWith('Check '), reason: '$error');
          expect(
            lines[2],
            server == hosted ? remedy : remedyNamingTheDefault,
            reason: '$error',
          );
        }
      }
    });

    test('says "the default" for the built-in server only', () {
      final error = _socket('Connection refused', 61);

      expect(
        connectionFailureMessage(error, hosted),
        contains('$hosted (the default):'),
      );
      expect(
        connectionFailureMessage(error, chosen),
        isNot(contains('(the default)')),
      );
    });

    test('carries no exception dump: no type name, no errno, no trace', () {
      final errors = <Object>[
        _socket('Connection refused', 61),
        _socket("Failed host lookup: 'x'", 8, 'not known'),
        _socket('Operation timed out', 60),
        const HandshakeException('Handshake error in client'),
        HttpException('Connection closed', uri: Uri.parse('$chosen/x')),
        TimeoutException('late'),
      ];
      for (final error in errors) {
        final message = connectionFailureMessage(error, chosen)!;
        expect(message, isNot(contains('Exception')), reason: '$error');
        expect(message, isNot(contains('errno')), reason: '$error');
        expect(message, isNot(contains('OS Error')), reason: '$error');
        expect(message, isNot(contains('#0')), reason: '$error');
        expect(message, isNot(contains('.dart')), reason: '$error');
      }
    });

    test('never repeats the request URL an HTTP error carries', () {
      // The login poll's URL holds the one-time device code.
      final error = HttpException(
        'Connection closed before full header was received',
        uri: Uri.parse(
          '$chosen/api/v1/auth/device?device_code=device-code-marker',
        ),
      );

      final message = connectionFailureMessage(error, chosen)!;

      expect(message, isNot(contains('device-code-marker')));
      expect(message, isNot(contains('device_code')));
      expect(message, isNot(contains('/api/v1')));
    });

    test('shows the address only, never credentials saved inside it', () {
      final message = connectionFailureMessage(
        _socket('Connection refused', 61),
        'https://name-marker:word-marker@push.example.invalid:8443/base'
        '?key=query-marker#f',
      )!;

      expect(message, contains('at https://push.example.invalid:8443/base:'));
      expect(message, isNot(contains('word-marker')));
      expect(message, isNot(contains('name-marker')));
      expect(message, isNot(contains('query-marker')));
    });

    test('keeps a long platform reason short', () {
      final message = connectionFailureMessage(
        HttpException('x' * 500),
        chosen,
      )!;

      expect(message.split('\n').first.length, lessThan(260));
      expect(message, contains('…'));
    });

    test('oneLine joins the same sentences for structured output', () {
      final error = _socket('Connection refused', 61);

      final oneLine = connectionFailureMessage(error, chosen, oneLine: true)!;

      expect(oneLine, isNot(contains('\n')));
      expect(
        oneLine,
        connectionFailureMessage(error, chosen)!.replaceAll('\n', ' '),
      );
    });
  });

  group('displayServerUrl', () {
    test('leaves a plain address as it was typed', () {
      expect(displayServerUrl(hosted), hosted);
      expect(
          displayServerUrl('http://localhost:8090'), 'http://localhost:8090');
      expect(displayServerUrl('  http://[::1]:8090  '), 'http://[::1]:8090');
      expect(
        displayServerUrl('https://push.example.invalid/base/'),
        'https://push.example.invalid/base/',
      );
    });

    test('drops user name, password, query and fragment', () {
      expect(
        displayServerUrl('https://u:p@push.example.invalid/base?x=1#frag'),
        'https://push.example.invalid/base',
      );
      expect(
        displayServerUrl('http://u:p@[::1]:8090'),
        'http://[::1]:8090',
      );
    });

    test('drops credentials even from a value that is not a usable URL', () {
      expect(displayServerUrl('//u:p@'), '//');
      expect(displayServerUrl('localhost:8090'), 'localhost:8090');
    });
  });
}
