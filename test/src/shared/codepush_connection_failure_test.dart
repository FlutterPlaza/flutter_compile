import 'dart:async';
import 'dart:io';

import 'package:flutter_compile/src/shared/codepush_connection_failure.dart';
import 'package:flutter_compile/src/shared/codepush_server_url.dart';
import 'package:flutter_compile/src/shared/constants.dart';
import 'package:test/test.dart';

/// A [SocketException] as the operating system reports it.
SocketException _socket(String message, [int? errno, String? osMessage]) =>
    SocketException(
      message,
      osError: errno == null ? null : OSError(osMessage ?? message, errno),
    );

/// [error], raised while the connection was being opened.
RequestFailure _connecting(Object error) =>
    RequestFailure(error, RequestStage.connecting);

/// [error], raised once the request was on its way.
RequestFailure _sent(Object error) => RequestFailure(error, RequestStage.sent);

void main() {
  const hosted = Constants.codePushDefaultServer;
  const chosen = 'http://localhost:8090';
  const remedy = 'To use a different server, run '
      '"fcp codepush login --server <url>" or '
      '"fcp config set codepush_server <url>".';
  const remedyNamingTheDefault =
      '$remedy The default is https://api.codepush.flutterplaza.com.';
  const arrived = 'The request may have reached the server';

  final refused = _socket('Connection refused', 61);
  final hostNotFound = _socket(
    "Failed host lookup: 'api.example.invalid'",
    8,
    'nodename nor servname provided, or not known',
  );
  const connectDeadline = SocketException(
    'HTTP connection timed out after 0:00:30.000000, '
    'host: api.example.invalid, port: 443',
  );
  final osTimeout = _socket('Operation timed out', 60);
  final unreachable = _socket('Network is unreachable', 51);
  final reset = _socket('Connection reset by peer', 54);
  const handshake = HandshakeException('Handshake error in client');
  final closedEarly = HttpException(
    'Connection closed before full header was received',
    uri: Uri.parse('$chosen/api/v1/account'),
  );

  group('connectionFailureKind', () {
    // Each row is the exception as that platform raises it.
    final rows = <String, (Object, ConnectionFailureKind)>{
      'refused, macOS': (refused, ConnectionFailureKind.refused),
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
        hostNotFound,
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
        connectDeadline,
        ConnectionFailureKind.timedOut,
      ),
      'timed out, macOS': (osTimeout, ConnectionFailureKind.timedOut),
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
        unreachable,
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
      'certificate not trusted': (handshake, ConnectionFailureKind.tls),
      'certificate rejected': (
        const CertificateException('Certificate is not valid'),
        ConnectionFailureKind.tls,
      ),
      'another TLS failure': (
        const TlsException('Connection terminated during handshake'),
        ConnectionFailureKind.tls,
      ),
      'connection reset': (reset, ConnectionFailureKind.other),
      'closed before an answer': (closedEarly, ConnectionFailureKind.other),
    };

    rows.forEach((name, row) {
      test(name, () {
        expect(connectionFailureKind(row.$1), row.$2);
        // Recording where it happened does not change what it is.
        expect(connectionFailureKind(_connecting(row.$1)), row.$2);
        expect(connectionFailureKind(_sent(row.$1)), row.$2);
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
        for (final server in [hosted, chosen, 'not a url']) {
          expect(
            connectionFailureMessage(error, server),
            isNull,
            reason: '$error, $server',
          );
        }
      }
    });
  });

  group('requestStep', () {
    test('passes the value through when nothing fails', () async {
      expect(await whileConnecting(() async => 7), 7);
      expect(await onceSent(() async => 'answer'), 'answer');
    });

    test('records the stage a connection failure happened at', () async {
      await expectLater(
        whileConnecting(() => Future<void>.error(reset)),
        throwsA(
          isA<RequestFailure>()
              .having((f) => f.stage, 'stage', RequestStage.connecting)
              .having((f) => f.cause, 'cause', same(reset)),
        ),
      );
      await expectLater(
        onceSent(() => Future<void>.error(reset)),
        throwsA(
          isA<RequestFailure>()
              .having((f) => f.stage, 'stage', RequestStage.sent)
              .having((f) => f.cause, 'cause', same(reset)),
        ),
      );
    });

    test('records it for a failure thrown before the first await', () async {
      await expectLater(
        whileConnecting<void>(() => throw refused),
        throwsA(
          isA<RequestFailure>()
              .having((f) => f.stage, 'stage', RequestStage.connecting),
        ),
      );
    });

    test('keeps the stage that was recorded first', () async {
      await expectLater(
        onceSent(() => whileConnecting(() => Future<void>.error(reset))),
        throwsA(
          isA<RequestFailure>()
              .having((f) => f.stage, 'stage', RequestStage.connecting),
        ),
      );
    });

    test('lets anything else through as it was thrown', () async {
      for (final error in <Object>[
        const FormatException('Unexpected character'),
        ArgumentError('No host specified in URI'),
        StateError('bad state'),
        const UnusableServerUrl('localhost:8090', 'it is not usable'),
      ]) {
        await expectLater(
          onceSent(() => Future<void>.error(error)),
          throwsA(same(error)),
          reason: '$error',
        );
      }
    });

    test('keeps the stack trace of the failure', () async {
      final trace = StackTrace.fromString('where it failed');
      Object? caught;
      StackTrace? caughtTrace;
      try {
        await onceSent(() => Future<void>.error(reset, trace));
      } catch (error, stackTrace) {
        caught = error;
        caughtTrace = stackTrace;
      }

      expect(caught, isA<RequestFailure>());
      expect('$caughtTrace', contains('where it failed'));
    });

    test('a recorded failure prints as the failure itself', () {
      expect('${_sent(reset)}', '$reset');
    });
  });

  group('requestMayHaveBeenSent', () {
    test('goes by the stage when it was recorded, whatever the error', () {
      for (final error in <Object>[
        refused,
        hostNotFound,
        connectDeadline,
        osTimeout,
        unreachable,
        reset,
        handshake,
        closedEarly,
        TimeoutException('late'),
      ]) {
        expect(
          requestMayHaveBeenSent(_connecting(error)),
          isFalse,
          reason: '$error',
        );
        expect(requestMayHaveBeenSent(_sent(error)), isTrue, reason: '$error');
      }
    });

    // Without a stage only the failures that cannot happen on an open
    // connection count as "nothing was sent".
    final rows = <String, (Object, bool)>{
      'a refused connection': (refused, false),
      'a refused connection, Windows': (
        _socket('Es konnte keine Verbindung hergestellt werden.', 10061),
        false,
      ),
      'a host name that does not resolve': (hostNotFound, false),
      'the connect deadline': (connectDeadline, false),
      'a failed TLS handshake': (handshake, false),
      'a rejected certificate': (
        const CertificateException('Certificate is not valid'),
        false,
      ),
      'an operating system timeout': (osTimeout, true),
      'an unreachable network': (unreachable, true),
      'a reset connection': (reset, true),
      'a connection closed before the answer': (closedEarly, true),
      'another TLS failure': (const TlsException('bad record'), true),
      'a caller-side deadline': (TimeoutException('late'), true),
    };

    rows.forEach((name, row) {
      test('without a stage, $name ${row.$2 ? 'may have' : 'has not'} sent it',
          () {
        expect(requestMayHaveBeenSent(row.$1), row.$2);
      });
    });
  });

  group('IfSent', () {
    test('every advice opens by saying the request may have arrived', () {
      expect(
        const IfSent.mayHave(
          'the release may have been created',
          check: 'Run "fcp codepush status" before you run this again.',
        ).advice,
        '$arrived: the release may have been created. Run "fcp codepush '
        'status" before you run this again.',
      );
      expect(
        const IfSent.harmless('A second request changes nothing.').advice,
        '$arrived. A second request changes nothing.',
      );
      expect(
        IfSent.readOnly.advice,
        '$arrived. It only reads from the server, so nothing was changed '
        'there.',
      );
      expect(
        IfSent.unknown.advice,
        '$arrived. Check what it did there before you run the command '
        'again.',
      );
    });
  });

  group('connectionFailureMessage, when nothing was sent', () {
    test('refused, on a server the developer chose', () {
      expect(
        connectionFailureMessage(_connecting(refused), chosen),
        'Could not reach the code push server at http://localhost:8090: '
        'the connection was refused.\n'
        'Check that the server is running and that the address is right.\n'
        '$remedyNamingTheDefault',
      );
    });

    test('host not found, on the default server', () {
      expect(
        connectionFailureMessage(
          _connecting(
            _socket(
              "Failed host lookup: 'api.codepush.flutterplaza.com'",
              8,
              'nodename nor servname provided, or not known',
            ),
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
        connectionFailureMessage(_connecting(connectDeadline), hosted),
        'Could not reach the code push server at '
        'https://api.codepush.flutterplaza.com (the default): it did not '
        'answer in time.\n'
        'Check your internet connection, VPN or firewall, then try again.\n'
        '$remedy',
      );
    });

    test('unreachable network, on the default server', () {
      expect(
        connectionFailureMessage(_connecting(unreachable), hosted),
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
        connectionFailureMessage(
          _connecting(error),
          'https://push.example.invalid',
        ),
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
        connectionFailureMessage(_connecting(error), hosted),
        contains(
          "Check this machine's date and time, and that no proxy is "
          'intercepting the connection.',
        ),
      );
    });

    test('a connection reset while it was being opened', () {
      expect(
        connectionFailureMessage(_connecting(reset), chosen),
        'Could not reach the code push server at http://localhost:8090: '
        'the connection failed (Connection reset by peer).\n'
        'Check that the address is right, including http:// or https://, '
        'and that the server is running.\n'
        '$remedyNamingTheDefault',
      );
    });

    test('every kind names the server, a check, and the way to choose another',
        () {
      final errors = <Object>[
        refused,
        hostNotFound,
        unreachable,
        osTimeout,
        handshake,
        reset,
        TimeoutException('late'),
      ];
      for (final server in [hosted, chosen]) {
        for (final error in errors) {
          final lines =
              connectionFailureMessage(_connecting(error), server)!.split('\n');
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
          expect(lines.join(), isNot(contains(arrived)), reason: '$error');
        }
      }
    });

    test('without a stage, the kinds that cannot follow a request still do',
        () {
      for (final error in <Object>[
        refused,
        hostNotFound,
        connectDeadline,
        handshake,
      ]) {
        expect(
          connectionFailureMessage(error, chosen),
          connectionFailureMessage(_connecting(error), chosen),
          reason: '$error',
        );
      }
    });
  });

  group('connectionFailureMessage, when the request may have been sent', () {
    test('a dropped connection, on a server the developer chose', () {
      expect(
        connectionFailureMessage(_sent(closedEarly), chosen),
        'The connection to the code push server at http://localhost:8090 '
        'was lost before its answer arrived (Connection closed before full '
        'header was received).\n'
        '$arrived. Check what it did there before you run the command '
        'again.\n'
        'If this keeps happening, check that the address is right, '
        'including http:// or https://, and your network connection. '
        '$remedyNamingTheDefault',
      );
    });

    test('a dropped connection, on the default server', () {
      expect(
        connectionFailureMessage(
          _sent(reset),
          hosted,
          ifSent: IfSent.readOnly,
        ),
        'The connection to the code push server at '
        'https://api.codepush.flutterplaza.com (the default) was lost '
        'before its answer arrived (Connection reset by peer).\n'
        '$arrived. It only reads from the server, so nothing was changed '
        'there.\n'
        'If this keeps happening, check your network connection, VPN or '
        'proxy. $remedy',
      );
    });

    test('no answer in time', () {
      expect(
        connectionFailureMessage(
          _sent(osTimeout),
          hosted,
          ifSent: const IfSent.mayHave(
            'the release may have been created',
            check: 'Run "fcp codepush status" before you run this again.',
          ),
        ),
        'The code push server at https://api.codepush.flutterplaza.com '
        '(the default) did not answer in time.\n'
        '$arrived: the release may have been created. Run "fcp codepush '
        'status" before you run this again.\n'
        'If this keeps happening, check your network connection, VPN or '
        'proxy. $remedy',
      );
    });

    test('goes by the stage even when the error looks like a refusal', () {
      expect(
        connectionFailureMessage(_sent(refused), chosen)!.split('\n')[1],
        IfSent.unknown.advice,
      );
    });

    test(
        'never says the server could not be reached, and never "try '
        'again"', () {
      final errors = <Object>[
        closedEarly,
        reset,
        osTimeout,
        unreachable,
        const TlsException('bad record'),
        TimeoutException('late'),
      ];
      for (final server in [hosted, chosen]) {
        for (final error in errors) {
          // With the stage recorded, and without: an error that can
          // follow a request is treated as if it did.
          for (final failure in [_sent(error), error]) {
            final message = connectionFailureMessage(failure, server)!;
            final lines = message.split('\n');
            expect(lines, hasLength(3), reason: '$error');
            expect(lines[0], contains('at $server'), reason: '$error');
            expect(lines[1], IfSent.unknown.advice, reason: '$error');
            expect(
              lines[2],
              endsWith(server == hosted ? remedy : remedyNamingTheDefault),
              reason: '$error',
            );
            expect(
              message.toLowerCase(),
              isNot(contains('try again')),
              reason: '$error',
            );
            expect(
              message,
              isNot(contains('Could not reach')),
              reason: '$error',
            );
          }
        }
      }
    });
  });

  group('connectionFailureMessage, when the address cannot be used', () {
    const error = UnusableServerUrl(
      'localhost:8090',
      'it must start with http:// or https://',
    );
    const what = 'The code push server address "localhost:8090" cannot be '
        'used: it must start with http:// or https://.';
    const how = 'Save a full address, for example '
        'https://api.codepush.flutterplaza.com (the default), with "fcp '
        'config set codepush_server <url>" or "fcp codepush login --server '
        '<url>".';

    test('says what is wrong with it and how to replace it', () {
      expect(connectionFailureMessage(error, 'localhost:8090'), '$what\n$how');
    });

    test('on one line for structured output', () {
      expect(
        connectionFailureMessage(error, 'localhost:8090', oneLine: true),
        '$what $how',
      );
    });
  });

  group('connectionFailureMessage', () {
    test('says "the default" for the built-in server only', () {
      expect(
        connectionFailureMessage(refused, hosted),
        contains('$hosted (the default):'),
      );
      expect(
        connectionFailureMessage(refused, chosen),
        isNot(contains('(the default)')),
      );
    });

    test('knows the built-in server however its address is written', () {
      for (final written in [
        '$hosted/',
        ' $hosted ',
        'HTTPS://API.CodePush.FlutterPlaza.com',
        '$hosted:443',
      ]) {
        final message = connectionFailureMessage(refused, written)!;
        expect(message, contains('(the default):'), reason: written);
        expect(message, endsWith(remedy), reason: written);
      }
    });

    test('carries no exception dump: no type name, no errno, no trace', () {
      final errors = <Object>[
        refused,
        hostNotFound,
        osTimeout,
        handshake,
        HttpException('Connection closed', uri: Uri.parse('$chosen/x')),
        TimeoutException('late'),
      ];
      for (final error in errors) {
        for (final failure in [error, _connecting(error), _sent(error)]) {
          final message = connectionFailureMessage(failure, chosen)!;
          expect(message, isNot(contains('Exception')), reason: '$error');
          expect(message, isNot(contains('errno')), reason: '$error');
          expect(message, isNot(contains('OS Error')), reason: '$error');
          expect(message, isNot(contains('#0')), reason: '$error');
          expect(message, isNot(contains('.dart')), reason: '$error');
        }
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

      for (final failure in [error, _connecting(error), _sent(error)]) {
        final message = connectionFailureMessage(failure, chosen)!;

        expect(message, isNot(contains('device-code-marker')));
        expect(message, isNot(contains('device_code')));
        expect(message, isNot(contains('/api/v1')));
      }
    });

    test('shows the address only, never credentials saved inside it', () {
      const withCredentials =
          'https://name-marker:word-marker@push.example.invalid:8443/base';

      for (final failure in [_connecting(refused), _sent(reset)]) {
        final message = connectionFailureMessage(failure, withCredentials)!;

        expect(message, contains('at https://push.example.invalid:8443/base'));
        expect(message, isNot(contains('word-marker')));
        expect(message, isNot(contains('name-marker')));
      }
    });

    test('keeps a long platform reason short', () {
      for (final failure in [
        _connecting(HttpException('x' * 500)),
        _sent(HttpException('x' * 500)),
      ]) {
        final message = connectionFailureMessage(failure, chosen)!;

        expect(message.split('\n').first.length, lessThan(280));
        expect(message, contains('${'x' * 160}…'));
        expect(message, isNot(contains('x' * 161)));
      }
    });

    test('oneLine joins the same sentences for structured output', () {
      for (final failure in [_connecting(refused), _sent(closedEarly)]) {
        final oneLine = connectionFailureMessage(
          failure,
          chosen,
          oneLine: true,
        )!;

        expect(oneLine, isNot(contains('\n')));
        expect(
          oneLine,
          connectionFailureMessage(failure, chosen)!.replaceAll('\n', ' '),
        );
      }
    });
  });
}
